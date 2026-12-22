# frozen_string_literal: true

require 'time'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/tracker_persistence'
require 'legion/gaia/mind/bond_evidence'

module Legion
  module Gaia
    # Extended only by BondRegistry: all live state remains on that registry.
    module BondPersistence
      include Legion::Logging::Helper

      def to_apollo_entries(**)
        readable = familiarity_readable?
        @mutex.synchronize do
          @bonds.values.filter_map do |value|
            next if value[:awaiting_evidence] || blocked?(identity: value[:identity])
            next if value[:automatic] && !readable

            Legion::Gaia::TrackerPersistence.snapshot_entry(
              identity: value[:identity], payload: value, tags: Legion::Gaia::BondRegistry::TO_APOLLO_TAGS,
              confidence: value[:strength]
            )
          end
        end
      end

      def from_apollo(store: nil, **)
        return false unless hydrate_lifecycle(store: store)

        records = Legion::Gaia::TrackerPersistence.entries_for(
          store: store, tags: Legion::Gaia::BondRegistry::TO_APOLLO_TAGS
        )
        records.sort_by { |row| Legion::Gaia::TrackerPersistence.record_order(entry: row) }.each do |row|
          restore_entry(row: row)
        end
        true
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.bond_registry.from_apollo')
        false
      end

      # A privacy barrier must be checked before reading any owner snapshot.
      # Unknown owner digests stay opaque until that person next appears.
      def restore_familiarity!(store:, **)
        return unless Legion::Gaia.current_mind_store?(store: store)

        readable = familiarity_readable?(store: store)
        identities = @mutex.synchronize do
          @familiarity_store = store
          @bonds.each_value { |value| value[:awaiting_evidence] = true if value[:automatic] }
          readable ? @bonds.keys : []
        end
        identities.each { |identity| recover_familiarity(identity: identity, store: store) }
      end

      def observe_committed!(identity:, event_id:, generation:, channel_id:, channel_identity:, **)
        store = @mutex.synchronize { @familiarity_store }
        return unless store && event_id && generation

        recover_familiarity(identity: identity, store: store, event_id: event_id, generation: generation,
                            channel_id: channel_id, channel_identity: channel_identity)
      end

      def hydrate_lifecycle(store:, **)
        # Until every barrier is verified, interrupted reads must deny access.
        mark_lifecycle_unavailable!
        return false unless store

        records = Legion::Gaia::TrackerPersistence.entries_for(
          store: store, tags: Legion::Gaia::BondRegistry::LIFECYCLE_TAGS
        )
        states = lifecycle_states(records: records)
        legacy = Legion::Gaia::TrackerPersistence.legacy_barrier_keys(store: store)
        @mutex.synchronize do
          @bond_states.merge!(states)
          @legacy_barriers = legacy
          @lifecycle_ready = true
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :error, operation: 'gaia.bond_registry.hydrate_lifecycle')
        false
      end

      def persist_lifecycle(identity:, state:, store:, **)
        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          record_bond_state!(identity: identity, state: state)
          return false unless store

          entry = Legion::Gaia::TrackerPersistence.snapshot_entry(
            identity: identity, payload: { state: state.to_s }, tags: Legion::Gaia::BondRegistry::LIFECYCLE_TAGS,
            confidence: 1.0, expires_at: '9999-12-31T23:59:59.999Z'
          )
          Legion::Gaia::TrackerPersistence.write_entry(store: store, entry: entry)
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :error, operation: 'gaia.bond_registry.persist_lifecycle')
        false
      end

      private

      # Containment reads its own store. Never perform that read under the
      # registry mutex, even when a previously earned score is cached.
      def familiarity_readable?(store: @familiarity_store)
        store && Legion::Gaia.current_mind_store?(store: store) &&
          Legion::Gaia.mind && Legion::Gaia.private_capability?(capability: :read)
      end

      def snapshot(value:, **)
        return if !value || value[:awaiting_evidence]

        result = value.transform_values { |item| item.is_a?(String) || item.is_a?(Time) ? item.dup : item }
        if result[:automatic]
          result[:strength] = Legion::Gaia::Mind::BondEvidence.projected_strength(
            strength: result[:strength], last_reinforced: result[:last_reinforced]
          )
          Legion::Gaia::Mind::BondEvidence.project!(value: result)
        end
        result
      end

      def recover_familiarity(identity:, store:, event_id: nil, generation: nil, channel_id: nil, channel_identity: nil)
        return unless Legion::Gaia::Mind::Store.valid_id?(value: identity) && !blocked?(identity: identity)
        return unless familiarity_readable?(store: store)

        state = store.read(identity: identity)
        evidence = state&.dig(:bond_evidence)
        return unless evidence
        return if event_id && (event_id != evidence[:last_event] || generation != state[:generation])

        project_evidence!(identity: identity, evidence: evidence, generation: state.fetch(:generation), store: store,
                          channel_id: channel_id, channel_identity: channel_identity)
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: :restore_familiarity)
        nil
      end

      def project_evidence!(identity:, evidence:, generation:, store:, channel_id:, channel_identity:)
        identity = identity.to_s.dup.freeze
        @mutex.synchronize do
          return nil if blocked?(identity: identity) || !store.equal?(@familiarity_store)

          value = @bonds[identity]
          value = nil if value && value[:automatic] && value[:observation_generation] != generation
          return snapshot(value: value) if projected?(value: value, revision: evidence.fetch(:revision))

          value ||= registration_attributes.merge(identity: identity, bond: :unknown,
                                                  role: :unknown, since: Time.at(evidence.fetch(:last_reinforced)).utc)
          value.delete(:awaiting_evidence)
          prior = value.dup
          apply_evidence!(value: value, evidence: evidence, generation: generation)
          value[:last_channel] = channel_id.to_sym if channel_id
          value[:preferred_channel] ||= channel_id&.to_sym
          value[:channel_identity] ||= channel_identity&.to_s&.dup
          @bonds[identity] = value
          @revision += 1 unless value == prior
          snapshot(value: value)
        end
      end

      def projected?(value:, revision:)
        value && !value[:awaiting_evidence] && value[:observation_revision].to_i >= revision
      end

      def apply_evidence!(value:, evidence:, generation:)
        revision = evidence.fetch(:revision)
        value[:automatic] = true if value[:bond] == :unknown
        value[:observation_revision] = revision
        value[:observation_generation] = generation
        value[:last_reinforced] = Time.at(evidence.fetch(:last_reinforced)).utc
        value[:reinforcement_count] = value[:automatic] ? revision : [revision, value[:reinforcement_count]].max
        return unless value[:automatic]

        value[:strength] = evidence.fetch(:strength)
        Legion::Gaia::Mind::BondEvidence.project!(value: value)
      end

      def lifecycle_states(records:)
        ordered = records.sort_by { |row| Legion::Gaia::TrackerPersistence.record_order(entry: row) }
        ordered.each_with_object({}) do |row, result|
          value = Legion::JSON.load(row[:content])
          unless valid_snapshot_identity?(value: value) && value[:state].is_a?(String) &&
                 Legion::Gaia::BondRegistry::BLOCKED_STATES.include?(value[:state].to_sym)
            raise IOError, 'invalid lifecycle barrier'
          end

          result[value[:identity]] = value[:state].to_sym
        end
      end

      def restore_entry(row:)
        value = Legion::JSON.load(row[:content])
        return unless valid_snapshot_identity?(value: value) && value[:bond]
        return if blocked?(identity: value[:identity])

        value = deserialize_bond(value: value, created_at: row[:created_at])
        # Automatic scores are never credentials. A snapshot only supplies the
        # lookup identity until the current private generation corroborates it.
        value[:awaiting_evidence] = true if value[:automatic]
        @mutex.synchronize { @bonds[value[:identity]] = value }
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.bond_registry.restore_entry')
      end

      def valid_snapshot_identity?(value:)
        return false unless value.is_a?(Hash) && value[:identity].is_a?(String) && !value[:identity].empty?

        value[:identity_key] == Legion::Gaia::TrackerPersistence.identity_tag(identity: value[:identity])
      end

      def bond_time(value:)
        Time.parse(value.to_s)
      rescue ArgumentError
        raise IOError, 'invalid bond timestamp'
      end

      def deserialize_bond(value:, created_at:)
        %i[bond role priority origin preferred_channel last_channel].each do |key|
          next if value[key].nil?
          raise IOError, 'invalid bond attribute' unless value[key].is_a?(String)

          value[key] = value[key].to_sym
        end
        value[:role] = value[:bond]
        value[:priority] ||= :normal
        value[:since] = bond_time(value: value[:since] || created_at || '1970-01-01T00:00:00Z')
        value[:last_reinforced] = bond_time(value: value[:last_reinforced]) if value[:last_reinforced]
        value[:strength] = Float(value[:strength] || 0, exception: false)
        value[:reinforcement_count] = Integer(value[:reinforcement_count] || 0, exception: false)
        validate_evidence!(value: value)
        value
      end

      def validate_evidence!(value:)
        if value.key?(:observation_revision)
          revision = value[:observation_revision]
          valid = revision.is_a?(Integer) && revision.positive? && value[:last_reinforced]
          raise IOError, 'invalid bond revision' unless valid
        end
        if value.key?(:automatic) && (value[:automatic] != true || !value[:observation_revision])
          raise IOError, 'invalid learned bond'
        end
        unless value[:strength]&.between?(0.0, 1.0) && value[:reinforcement_count] && value[:reinforcement_count] >= 0
          raise IOError, 'invalid bond evidence'
        end
      end
    end
  end
end
