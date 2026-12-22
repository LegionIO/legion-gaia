# frozen_string_literal: true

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

        def dirty?(**)
          @mutex.synchronize { @revision != @clean_revision }
        end

        def dirty_revision(**)
          @mutex.synchronize { @revision }
        end

        def mark_clean!(revision:, **)
          @mutex.synchronize { @clean_revision = revision if @revision == revision }
        end

        def to_apollo_entries(**)
          @mutex.synchronize do
            raise IOError, 'attribution hydration unavailable' if @hydration_failed

            @states.filter_map do |identity, state|
              barrier = Legion::Gaia::BondRegistry.bond_state(identity: identity)
              next if %i[terminated revoked].include?(barrier)

              journal_entry(identity: identity, state: state)
            end
          end
        end

        def from_apollo(store:, **)
          Legion::Gaia::TrackerPersistence.write_lock.synchronize do
            # Refuse claims and writes until every tombstone has been checked.
            @mutex.synchronize { @hydration_failed = true }
            policy = Legion::Settings[:gaia][:learning][:attribution]
            Legion::Gaia::Settings.validate_attribution!(policy: policy)
            entries = Legion::Gaia::TrackerPersistence.entries_for(
              store: store, tags: Legion::Gaia::ResponseAttribution::TAGS
            )
            snapshots = entries.map { |entry| parse_snapshot(entry: entry) }
            @mutex.synchronize do
              snapshots.group_by { |snapshot,| snapshot[:identity].to_s }.each do |identity, candidates|
                snapshot = candidates.max_by do |data, updated_at, id|
                  [data[:erased] ? 1 : 0, data[:revision].to_i, updated_at, id]
                end.first
                restore_snapshot(identity: identity, snapshot: snapshot, policy: policy)
              end
              @hydration_failed = false
            end
          end
          true
        rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: 'gaia.response_attribution.from_apollo')
          false
        end

        def reset!(**)
          @mutex.synchronize do
            @states = {}
            @revision = 0
            @clean_revision = 0
            @hydration_failed = false
            @correction_receipts = {}
            @pending_exposures = {}
          end
        end

        private

        def with_pending_delivery(identity:, context_key:, dialogue_scope:, conversation_id: nil, **links)
          references = links.slice(:response_id, :advisory_id, :in_reply_to, :exchange_id).compact
          return unless context_key && dialogue_scope && references.any?
          return unless references.values.all? { |id| id.is_a?(String) && !id.strip.empty? }
          return if Legion::Gaia::BondRegistry.blocked?(identity: identity)

          @mutex.synchronize do
            state = @states[identity.to_s]
            next unless state && !state[:erased] && !@hydration_failed && @revision == @clean_revision

            observation = references.merge(context_key: context_key, conversation_id: conversation_id,
                                           dialogue_scope: dialogue_scope)
            receipt = feedback_match(identity: identity, state: state, observation: observation)[:receipt]
            yield receipt if receipt
          end
        end

        def journal_entry(identity:, state:)
          # Persist rows, not dynamic digest keys that a JSON reader would intern.
          payload = state.merge(proposals: {}, tombstones: state[:tombstones].values)
          Legion::Gaia::TrackerPersistence.snapshot_entry(
            identity: identity, payload: payload, tags: Legion::Gaia::ResponseAttribution::TAGS
          )
        end

        # Keep only owner-scoped equality checks once the full receipt expires.
        # A reply may reference an advisory, exchange or response interchangeably.
        def reference_digest(identity:, value:)
          return if value.nil?

          Digest::SHA256.hexdigest(Legion::JSON.dump([Legion::Gaia.agent_id, identity.to_s, value.to_s]))
        end

        def retire_receipt!(identity:, state:, receipt:)
          row = TOMBSTONE_FIELDS.to_h do |field|
            value = field == :context_key ? receipt[field] || 'global' : receipt[field]
            [field, reference_digest(identity: identity, value: value)]
          end
          state[:tombstones][row.fetch(:advisory_id)] = row
        end

        def recorded_advisory?(identity:, state:, advisory_id:)
          state[:receipts].key?(advisory_id) ||
            state[:tombstones].key?(reference_digest(identity: identity, value: advisory_id))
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

          keys = correlation.transform_values { |value| reference_digest(identity: identity, value: value) }
          if keys[:advisory_id]
            row = index[keys[:advisory_id]]
            return row if row && correlated?(receipt: row, correlation: keys)

            return
          end
          index.each_value.find { |row| correlated?(receipt: row, correlation: keys) }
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

        def restore_snapshot(identity:, snapshot:, policy:, **)
          current = @states[identity]
          return if current && current[:erased]
          return if current && !snapshot[:erased] && current[:revision].to_i > snapshot[:revision].to_i

          @states[identity] = {
            revision: snapshot[:revision].to_i, erased: snapshot[:erased] == true,
            proposals: {}, compacted: snapshot[:compacted] == true,
            tombstones: restore_tombstones(rows: snapshot.fetch(:tombstones, [])),
            receipts: snapshot[:receipts].to_h { |key, value| [key.to_s, value] }
          }
          compact_receipts(identity: identity, state: @states[identity], policy: policy)
          index_exposures(identity: identity, state: @states[identity])
          corrections = @states[identity][:receipts].values.select do |receipt|
            receipt[:feedback_evidence]&.dig(:source).to_s == 'explicit'
          end
          @correction_receipts[identity] = corrections.last([policy[:max_corrections], corrections.size].min)
        end

        def state_for(identity:)
          @states[identity.to_s] ||= { revision: 0, proposals: {}, receipts: {}, tombstones: {}, erased: false }
        end

        def changed!(state:)
          state[:revision] += 1
          @revision += 1
        end

        def persist(store:, identity:)
          return false unless store && Legion::Gaia::BondRegistry.lifecycle_ready?

          entry, revision = @mutex.synchronize do
            return false if @hydration_failed

            [journal_entry(identity: identity, state: @states.fetch(identity)), @revision]
          end
          return false unless Legion::Gaia::TrackerPersistence.write_entry(entry: entry, store: store)

          # A failed write for a different owner must remain dirty until a full flush.
          @mutex.synchronize { @clean_revision = revision if @clean_revision + 1 == revision }
          true
        rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: 'gaia.receipt.persist')
          false
        end
      end
    end
  end
end
