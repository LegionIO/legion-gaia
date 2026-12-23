# frozen_string_literal: true

require 'time'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/tracker_persistence'
require 'legion/gaia/mind/bond_evidence'

module Legion
  module Gaia
    # The live barrier is visible before a write starts. Only its owner can
    # acknowledge the write. A concurrent request returns immediately.
    module BondLifecycle
      include Legion::Logging::Helper

      def lifecycle_identities(**) = @ledger.get.barriers.keys

      # The private SQLite event and a periodic bond snapshot have different
      # lifetimes. An interrupted first turn may have durable work with no
      # cached bond yet. Always honor the revocation ledger. A legacy hashed
      # barrier needs a known identity before it can be ruled out.
      def authorized_owner?(**, &)
        prior = @ledger.get
        return false unless prior.ready
        return false if prior.barriers.keys.any?(&)

        unless prior.legacy.empty?
          identity = prior.bonds.keys.find(&)
          return false unless identity && !prior.blocked?(identity: identity)
        end
        current = @ledger.get
        current.ready && current.generation.equal?(prior.generation) && current.barriers.equal?(prior.barriers) &&
          current.legacy.equal?(prior.legacy)
      end

      # In-memory barrier only. Privacy operations must call persist_lifecycle.
      def record_bond_state!(caller_identity = nil, barrier = nil, identity: caller_identity, state: barrier, **)
        identity = identity.to_s.dup.freeze
        state = lifecycle_barrier(state: state)

        @ledger.update do |current|
          return false if current.attempts.key?(identity)

          current.with(barriers: current.barriers.merge(identity => state).freeze)
        end
        state
      end
      alias set_bond_state record_bond_state!

      def bond_state(caller_identity = nil, identity: caller_identity, **) = @ledger.get.state_for(identity: identity)

      def blocked?(identity:, **) = @ledger.get.blocked?(identity: identity)

      def lifecycle_ready?(**) = @ledger.get.ready

      def mark_lifecycle_unavailable!(**)
        @ledger.update { |current| current.with(ready: false, hydration: nil) }.ready
      end

      def terminating?(caller_identity = nil, identity: caller_identity,
                       **)
        @ledger.get.barriers[identity.to_s] == :terminating
      end

      def terminated?(caller_identity = nil, identity: caller_identity,
                      **)
        @ledger.get.barriers[identity.to_s] == :terminated
      end

      def claim_lifecycle!(identity:, state:, **)
        identity = identity.to_s.dup.freeze
        state = lifecycle_barrier(state: state)
        operation = Object.new.freeze
        barrier = state == :terminated ? :terminating : state
        @ledger.update do |current|
          return nil if current.attempts.key?(identity)
          return nil if state == :revoked && %i[terminating terminated].include?(current.barriers[identity])

          current.with(attempts: current.attempts.merge(identity => operation).freeze,
                       barriers: current.barriers.merge(identity => barrier).freeze)
        end
        operation
      end

      def release_lifecycle!(identity:, operation:, **)
        @ledger.update do |current|
          return nil unless operation && current.attempts[identity].equal?(operation)

          current.with(attempts: current.attempts.except(identity).freeze)
        end
        operation
      end

      def persist_lifecycle(identity:, state:, store:, operation: nil, **)
        identity = identity.to_s.dup.freeze
        state = lifecycle_barrier(state: state)
        direct = operation.nil?
        operation ||= claim_lifecycle!(identity: identity, state: state)
        return false unless operation && store && @ledger.get.attempts[identity].equal?(operation)

        entry = Legion::Gaia::TrackerPersistence.snapshot_entry(
          identity: identity, payload: { state: state.to_s }, tags: Legion::Gaia::BondRegistry::LIFECYCLE_TAGS,
          confidence: 1.0, expires_at: '9999-12-31T23:59:59.999Z'
        )
        unless Legion::Gaia::TrackerPersistence.write_entry(store: store, entry: entry)
          log.warn("[gaia] action=persist_lifecycle state=#{state} durable=false reason=not_acknowledged")
          return false
        end

        @ledger.update do |current|
          return false unless current.attempts[identity].equal?(operation)

          current.with(barriers: current.barriers.merge(identity => state).freeze)
        end
        log.info { "[gaia] action=persist_lifecycle state=#{state} durable=true" }
        true
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :error, operation: 'gaia.bond_registry.persist_lifecycle')
        false
      ensure
        release_lifecycle!(identity: identity, operation: operation) if direct && operation
      end

      def hydrate_lifecycle(store:, **)
        # A delayed, superseded read cannot reopen a failed or new installation.
        hydration = Object.new.freeze
        @ledger.update { |current| current.with(ready: false, hydration: hydration) }
        return false unless store

        records = Legion::Gaia::TrackerPersistence.entries_for(
          store: store, tags: Legion::Gaia::BondRegistry::LIFECYCLE_TAGS
        )
        states = lifecycle_states(records: records)
        legacy = Legion::Gaia::TrackerPersistence.legacy_barrier_keys(store: store)
        hydrated = @ledger.update do |current|
          return false unless current.hydration.equal?(hydration)

          current.with(barriers: states.merge(current.barriers).freeze,
                       legacy: legacy.merge(current.legacy).freeze, ready: true)
        end
        log.debug { "[gaia] action=hydrate_lifecycle barriers=#{hydrated.barriers.size} legacy=#{legacy.size}" }
        hydrated.ready
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :error, operation: 'gaia.bond_registry.hydrate_lifecycle')
        false
      end

      private

      def lifecycle_barrier(state:)
        state = state.to_sym
        return state if Legion::Gaia::BondRegistry::BLOCKED_STATES.include?(state)

        raise ArgumentError, 'invalid lifecycle barrier'
      end
    end

    # Extended only by BondRegistry: all live state remains on that registry.
    module BondPersistence
      include Legion::Logging::Helper
      include Legion::Gaia::BondLifecycle

      def to_apollo_entries(**)
        prior = @ledger.get
        readable = familiarity_readable?(store: prior.store)
        entries = prior.bonds.values.filter_map do |value|
          next if value[:awaiting_evidence] || blocked?(identity: value[:identity])
          next if value[:automatic] && !readable

          Legion::Gaia::TrackerPersistence.snapshot_entry(
            identity: value[:identity], payload: value, tags: Legion::Gaia::BondRegistry::TO_APOLLO_TAGS,
            confidence: value[:strength]
          )
        end
        raise IOError, 'bond registry was reset' unless @ledger.get.generation.equal?(prior.generation)

        entries
      end

      def from_apollo(store: nil, **)
        return false unless hydrate_lifecycle(store: store)

        prior = @ledger.get
        return false unless prior.ready && prior.hydration

        records = Legion::Gaia::TrackerPersistence.entries_for(
          store: store, tags: Legion::Gaia::BondRegistry::TO_APOLLO_TAGS
        )
        restored = {}
        records.sort_by { |row| Legion::Gaia::TrackerPersistence.record_order(entry: row) }.each do |row|
          value = restore_entry(row: row)
          restored[value[:identity]] = value if value
        end
        @ledger.update do |current|
          return false unless current.ready && current.hydration.equal?(prior.hydration)

          eligible = restored.select do |identity, _|
            !current.blocked?(identity: identity) && current.bonds[identity].equal?(prior.bonds[identity])
          end
          current.with(bonds: current.bonds.merge(eligible).freeze)
        end
        log.debug { "[gaia] action=restore_bonds records=#{records.size} candidates=#{restored.size}" }
        true
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.bond_registry.from_apollo')
        false
      end

      # A privacy barrier must be checked before reading any owner snapshot.
      # Unknown owner digests stay opaque until that person next appears.
      def restore_familiarity!(store:, **)
        prior = @ledger.get
        return unless Legion::Gaia.current_mind_store?(store: store)

        readable = familiarity_readable?(store: store)
        current = @ledger.update do |state|
          return nil unless state.ready && state.generation.equal?(prior.generation)

          bonds = state.bonds.transform_values do |value|
            value[:automatic] ? value.merge(awaiting_evidence: true).freeze : value
          end
          state.with(store: store, bonds: bonds.freeze)
        end
        log.debug { "[gaia] action=restore_familiarity candidates=#{current.bonds.size} readable=#{readable == true}" }
        current.bonds.each_key { |identity| recover_familiarity(identity: identity, store: store) } if readable
        true
      end

      def observe_committed!(identity:, event_id:, generation:, channel_id:, channel_identity:, **)
        store = @ledger.get.store
        return unless store && event_id && generation

        value = recover_familiarity(identity: identity, store: store, event_id: event_id, generation: generation,
                                    channel_id: channel_id, channel_identity: channel_identity)
        log.debug do
          "[gaia] action=observe_committed event_id=#{event_id} channel=#{channel_id} projected=#{!value.nil?}"
        end
        value
      end

      private

      # Containment reads its own store. Do this outside the publication step.
      def familiarity_readable?(store:)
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

        before = @ledger.get.bonds[identity]
        state = store.read(identity: identity)
        evidence = state&.dig(:bond_evidence)
        return unless evidence
        return if event_id && (event_id != evidence[:last_event] || generation != state[:generation])

        project_evidence!(identity: identity, evidence: evidence, generation: state.fetch(:generation), store: store,
                          channel_id: channel_id, channel_identity: channel_identity, before: before)
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: :restore_familiarity)
        nil
      end

      def project_evidence!(identity:, evidence:, generation:, store:, channel_id:, channel_identity:, before:)
        identity = identity.to_s.dup.freeze
        channel_id = channel_id&.to_sym
        channel_identity = channel_identity&.to_s&.dup
        updated = @ledger.update do |current|
          return nil if current.blocked?(identity: identity) || !store.equal?(current.store)

          previous = current.bonds[identity]
          if stale_generation?(value: previous, generation: generation)
            return nil unless previous.equal?(before)

            previous = nil
          end
          next current if projected?(value: previous, revision: evidence.fetch(:revision))

          value = previous&.dup || registration_attributes.merge(
            identity: identity, bond: :unknown, role: :unknown, since: Time.at(evidence.fetch(:last_reinforced)).utc
          )
          value.delete(:awaiting_evidence)
          apply_evidence!(value: value, evidence: evidence, generation: generation)
          value[:last_channel] = channel_id if channel_id
          value[:preferred_channel] ||= channel_id
          value[:channel_identity] ||= channel_identity
          changed = value != previous&.except(:awaiting_evidence)
          current.write_bond(identity: identity, value: value, changed: changed)
        end
        snapshot(value: updated.bonds[identity])
      end

      def stale_generation?(value:, generation:)
        value && value[:automatic] && value[:observation_generation] != generation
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
        value.freeze
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.bond_registry.restore_entry')
        nil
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
