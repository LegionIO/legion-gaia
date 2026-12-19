# frozen_string_literal: true

require 'time'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/tracker_persistence'

module Legion
  module Gaia
    # Extended only by BondRegistry: all live state remains on that registry.
    module BondPersistence
      include Legion::Logging::Helper

      def to_apollo_entries(**)
        @mutex.synchronize do
          @bonds.values.filter_map do |value|
            next if blocked?(identity: value[:identity])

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
        unless value[:strength]&.between?(0.0, 1.0) && value[:reinforcement_count] && value[:reinforcement_count] >= 0
          raise IOError, 'invalid bond evidence'
        end

        value
      end
    end
  end
end
