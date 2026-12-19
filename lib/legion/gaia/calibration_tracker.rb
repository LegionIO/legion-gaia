# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/bond_registry'
require 'legion/gaia/tracker_persistence'

module Legion
  module Gaia
    # The provider owns calibration math and live state; this adapter supplies the
    # identity boundary absent from its global-tag persistence contract.
    class CalibrationTracker
      include Legion::Logging::Helper

      TAGS = %w[gaia_calibration].freeze

      def initialize(identity:, tracker:, **)
        raise ArgumentError, 'identity is required' if identity.to_s.empty?

        @identity = identity.to_s.dup.freeze
        @tracker = tracker
        @identity_tag = Legion::Gaia::TrackerPersistence.identity_tag(identity: @identity)
        @agent_tag = Legion::Gaia::TrackerPersistence.agent_tag
      end

      # Baseline updates do not mark the revisionless provider dirty. Conservatively
      # snapshot every periodic flush rather than silently drop those live changes.
      def dirty?(**)
        true
      end

      # The provider does not expose a monotonic revision for acknowledgement.
      def dirty_revision(**)
        nil
      end

      def mark_clean!(**)
        @tracker.mark_clean!
      end

      def to_apollo_entries(**)
        raise IOError, 'calibration belongs to another agent' unless scope_current?
        return [] if Legion::Gaia::BondRegistry.blocked?(identity: @identity)

        @tracker.to_apollo_entries.map do |entry|
          content = Legion::JSON.load(entry.fetch(:content))
          raise TypeError, 'calibration snapshot must be an object' unless content.is_a?(Hash)

          Legion::Gaia::TrackerPersistence.snapshot_entry(
            identity: @identity, payload: content, tags: Array(entry[:tags]) + TAGS,
            confidence: entry[:confidence], expires_at: entry[:expires_at]
          )
        end
      end

      def from_apollo(store:, **)
        return false unless scope_current? && store && Legion::Gaia::BondRegistry.lifecycle_ready?
        return true if Legion::Gaia::BondRegistry.blocked?(identity: @identity)

        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          rows = Legion::Gaia::TrackerPersistence.entries_for(store: store, tags: TAGS + [@identity_tag])
          return true if rows.empty?

          weights, history = latest_snapshots(rows: rows)
          return false unless weights

          view = Legion::Gaia::CalibrationTracker::QueryView.new(entries: [weights])
          return false unless @tracker.from_apollo(store: view) == true

          @tracker.history.replace(history)
          true
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.calibration_tracker.from_apollo')
        false
      end

      private

      def scope_current?
        @agent_tag == Legion::Gaia::TrackerPersistence.agent_tag
      end

      def latest_snapshots(rows:)
        weights = nil
        history = {}
        ordered = rows.sort_by { |entry| Legion::Gaia::TrackerPersistence.record_order(entry: entry) }
        ordered.reverse_each do |entry|
          content = Legion::JSON.load(entry[:content])
          next unless content.is_a?(Hash) && content[:identity] == @identity && content[:identity_key] == @identity_tag

          if valid_weights?(content: content)
            weights ||= entry
          elsif valid_history?(content: content)
            history[content[:advisory_type]] ||= content[:events].map { |event| event.transform_keys(&:to_s) }
          end
        rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: 'gaia.calibration_tracker.restore_entry')
        end
        [weights, history]
      end

      def valid_history?(content:)
        content[:advisory_type].is_a?(String) && content[:events].is_a?(Array) && content[:events].all?(Hash)
      end

      def valid_weights?(content:)
        return false unless content[:weights].is_a?(Hash)
        return false unless content[:weights].values.all? do |value|
          value.is_a?(Numeric) && value.finite? && value.between?(0.0, 1.0)
        end
        return true if content[:baselines].nil?

        content[:baselines].is_a?(Hash) && content[:baselines].values.all? do |value|
          value.nil? || (value.is_a?(Numeric) && value.finite? && value >= 0)
        end
      end

      # Read-only provider query view. It cannot fall through to a global query.
      class QueryView
        include Legion::Logging::Helper

        def initialize(entries:, **)
          @entries = entries.map do |entry|
            tags = entry[:tags].is_a?(String) ? Legion::JSON.load(entry[:tags]) : Array(entry[:tags])
            entry.merge(tags: tags)
          end
        end

        def query(tags: [], **)
          results = @entries.select { |entry| Array(tags).all? { |tag| entry[:tags].include?(tag) } }
          { success: true, results: results }
        end
      end
    end
  end
end
