# frozen_string_literal: true

require 'legion/gaia/key_encoding'

require 'digest/sha2'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/settings'
require 'legion/gaia/bond_registry'
require 'legion/gaia/tracker_persistence'
require 'legion/gaia/correction'

module Legion
  module Gaia
    module ResponseAttribution
      # Persistence methods execute on ResponseAttribution's single state owner.
      module Journal
        include Legion::Logging::Helper

        TOMBSTONE_FIELDS = %i[advisory_id feedback_id conversation_id exchange_id response_id context_key].freeze
        DIGEST = /\A[0-9a-f]{64}\z/

        def dirty?(**) = @journal.get.dirty.any?

        def dirty_revision(**) = @journal.get.revision

        def mark_clean!(revision:, **)
          @journal.update do |current|
            return nil if current.loading || current.revision != revision

            current.with(dirty: {}.freeze)
          end.revision
        end

        def to_apollo_entries(**)
          current = @journal.get
          raise IOError, 'attribution hydration unavailable' if current.loading

          current.owners.filter_map do |identity, state|
            barrier = Legion::Gaia::BondRegistry.bond_state(identity: identity)
            next if %i[terminated revoked].include?(barrier)

            journal_entry(identity: identity, state: state)
          end
        end

        def from_apollo(store:, **)
          # Refuse claims and writes until every tombstone has been checked.
          attempt = @journal.update { |current| current.with(loading: true, revision: current.revision + 1) }
          policy = Legion::Settings[:gaia][:learning][:attribution]
          Legion::Gaia::Settings.validate_attribution!(policy: policy)
          entries = Legion::Gaia::TrackerPersistence.entries_for(
            store: store, tags: Legion::Gaia::ResponseAttribution::TAGS
          )
          owners, dirty = restored_owners(entries: entries, prior: attempt, policy: policy)
          @journal.update do |current|
            return false unless current.revision == attempt.revision

            current.with(owners: current.owners.merge(owners).freeze, dirty: dirty, loading: false)
          end
          true
        rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: 'gaia.response_attribution.from_apollo')
          false
        end

        def reset!(**)
          @journal.update { |current| current.class.empty(revision: current.revision + 1) }
        end

        private

        def latest_snapshots(entries:)
          snapshots = entries.map { |entry| parse_snapshot(entry: entry) }
          snapshots.group_by { |snapshot,| snapshot[:identity].to_s }.transform_values do |candidates|
            candidates.max_by do |data, updated_at, id|
              [data[:erased] ? 1 : 0, data[:revision].to_i, updated_at, id]
            end.first
          end
        end

        def restored_owners(entries:, prior:, policy:)
          dirty = prior.dirty.dup
          owners = latest_snapshots(entries: entries).filter_map do |identity, data|
            state = restore_snapshot(identity: identity, snapshot: data, policy: policy,
                                     current: prior.owners[identity])
            next unless state

            dirty.delete(identity)
            # An older erasure wins, but its raised revision still needs a flush.
            dirty[identity] = true if state[:revision] > data[:revision].to_i
            [identity, state]
          end
          [owners.to_h, dirty.freeze]
        end

        def empty_owner
          { revision: 0, proposals: {}, receipts: {}, tombstones: {}, erased: false,
            planning: {}, exposures: {}, corrections: [] }
        end

        def journal_entry(identity:, state:)
          # Only the durable rows go to Apollo. Per-process reservations and
          # indexes are rebuilt or abandoned on restart.
          payload = state.slice(:revision, :erased, :compacted, :receipts, :pending_teams)
                         .merge(proposals: {}, tombstones: state[:tombstones].values)
          Legion::Gaia::TrackerPersistence.snapshot_entry(
            identity: identity, payload: payload, tags: Legion::Gaia::ResponseAttribution::TAGS
          )
        end

        # Keep only owner-scoped equality checks once the full receipt expires.
        # A reply may reference an advisory, exchange or response interchangeably.
        def reference_digest(identity:, value:, format: :compact)
          return if value.nil?

          Legion::Gaia::KeyEncoding.digest(parts: [Legion::Gaia.agent_id, identity.to_s, value.to_s], format: format)
        end

        def retire_receipt!(identity:, state:, receipt:)
          row = TOMBSTONE_FIELDS.to_h do |field|
            value = field == :context_key ? receipt[field] || 'global' : receipt[field]
            [field, reference_digest(identity: identity, value: value)]
          end
          state[:tombstones][row.fetch(:advisory_id)] = row
        end

        def recorded_advisory?(identity:, state:, advisory_id:)
          state[:receipts].key?(advisory_id) || Legion::Gaia::KeyEncoding::FORMATS.any? do |format|
            state[:tombstones].key?(reference_digest(identity: identity, value: advisory_id, format: format))
          end
        end

        # A scoped turn can have several transport attempts. Older proposals
        # without a project binding retain their explicit ambiguity checks.
        def delivered_turn?(identity:, state:, proposal:)
          unless proposal[:selected].key?(:context_key) && proposal[:conversation_id] && proposal[:exchange_id]
            return false
          end

          scope = proposal.slice(:conversation_id, :exchange_id, :context_key)
          state[:receipts].each_value.any? { |receipt| correlated?(receipt: receipt, correlation: scope) } ||
            !retired_match(identity: identity, state: state, correlation: scope).nil?
        end

        def retired_match(identity:, state:, correlation:)
          index = state[:tombstones]
          return if index.empty?

          Legion::Gaia::KeyEncoding::FORMATS.each do |format|
            keys = correlation.transform_values do |value|
              reference_digest(identity: identity, value: value, format: format)
            end
            row = if keys[:advisory_id]
                    candidate = index[keys[:advisory_id]]
                    candidate if candidate && correlated?(receipt: candidate, correlation: keys)
                  else
                    index.each_value.find { |candidate| correlated?(receipt: candidate, correlation: keys) }
                  end
            return row if row
          end
          nil
        end

        def restore_tombstones(rows:)
          raise IOError, 'invalid attribution tombstones' unless rows.is_a?(Array)

          rows.each_with_object({}) do |row, index|
            unless row.is_a?(Hash) && row.size == TOMBSTONE_FIELDS.size && (row.keys - TOMBSTONE_FIELDS).empty? &&
                   row[:advisory_id] && row[:context_key] && !index.key?(row[:advisory_id]) &&
                   row.values.compact.all? { |value| value.is_a?(String) && DIGEST.match?(value) }
              raise IOError, 'invalid attribution tombstone'
            end

            index[row[:advisory_id]] = row
          end
        end

        def parse_snapshot(entry:)
          snapshot = Legion::JSON.load(entry.fetch(:content))
          raise IOError, 'invalid attribution snapshot' unless valid_snapshot?(snapshot: snapshot)

          snapshot[:tombstones] = restore_tombstones(rows: snapshot.fetch(:tombstones, []))
          snapshot[:receipts].each_value do |receipt|
            raise IOError, 'invalid feedback progress' unless valid_effect_plan?(receipt: receipt)

            evidence = receipt[:feedback_evidence]
            receipt[:feedback_evidence] = Legion::Gaia::Correction.screened(payload: evidence, stored: true) if evidence
          end

          [snapshot, entry[:updated_at].to_s, entry[:id].to_i]
        end

        def valid_snapshot?(snapshot:)
          snapshot.is_a?(Hash) && !snapshot[:identity].to_s.empty? &&
            snapshot[:receipts].is_a?(Hash) && snapshot[:proposals].is_a?(Hash) &&
            snapshot[:receipts].values.all? do |receipt|
              receipt.is_a?(Hash) && (receipt[:feedback_evidence].nil? || receipt[:feedback_evidence].is_a?(Hash))
            end
        end

        def restore_snapshot(identity:, snapshot:, policy:, current:, **)
          return if current && current[:erased]

          if snapshot[:erased] == true
            revision = [current&.dig(:revision).to_i, snapshot[:revision].to_i].max
            return empty_owner.merge(erased: true, revision: revision).each_value(&:freeze).freeze
          end

          # Re-reading the same durable revision must not reopen a live
          # exposure or discard a plan that is still being prepared.
          return if current && current[:revision].positive? && current[:revision] >= snapshot[:revision].to_i

          state = empty_owner.merge(
            revision: snapshot[:revision].to_i,
            compacted: snapshot[:compacted] == true, tombstones: snapshot[:tombstones],
            receipts: snapshot[:receipts].to_h { |key, value| [key.to_s, value] }
          )
          restore_teams!(state: state, snapshot: snapshot)
          compact_receipts(identity: identity, state: state, policy: policy)
          index_exposures(identity: identity, state: state)
          state[:corrections] = correction_ids(receipts: state[:receipts], limit: policy[:max_corrections])
          state.each_value(&:freeze)
          state.freeze
        end

        def correction_ids(receipts:, limit:)
          ids = receipts.filter_map { |id, row| id if row.dig(:feedback_evidence, :source).to_s == 'explicit' }
          ids.size > limit ? ids.last(limit) : ids
        end

        def current_change?(identity:, change:, current:)
          return false if current.loading || !current.generation.equal?(change.generation)

          state = current.owners[identity]
          prior = change.owners.fetch(identity)
          return false unless state && state[:revision] == prior[:revision] && state[:erased] == prior[:erased]
          return false unless Legion::Gaia::BondRegistry.lifecycle_ready?

          state[:erased] || !Legion::Gaia::BondRegistry.blocked?(identity: identity)
        end

        def persist(store:, identity:, change:)
          started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          return false unless store && current_change?(identity: identity, change: change, current: @journal.get)

          entry = journal_entry(identity: identity, state: change.owners.fetch(identity))
          written = Legion::Gaia::TrackerPersistence.write_entry(entry: entry, store: store) do
            current_change?(identity: identity, change: change, current: @journal.get)
          end
          return false unless written

          @journal.update do |current|
            return false unless current_change?(identity: identity, change: change, current: current)

            current.with(dirty: current.dirty.except(identity).freeze)
          end
          acknowledged = true
        rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: 'gaia.receipt.persist')
          false
        ensure
          duration = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
          revision = change.owners.fetch(identity)[:revision]
          if acknowledged
            log.info("Receipt journal saved revision=#{revision} duration_ms=#{duration}", duration_ms: duration)
          else
            log.warn("Receipt journal unconfirmed revision=#{revision} duration_ms=#{duration}", duration_ms: duration)
          end
        end
      end
    end
  end
end
