# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # GAIA02 section 12: preserve later records without using them.
      module FutureRecords
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        MEASUREMENT = %i[id task focus method success source at reference approval v provider implementation input
                         occurrence observation consumption assessment].freeze
        PREPARATION = %i[goal_id revision task focus question first_check evidence_count attempts successes status
                         method v provider implementation].freeze

        def self.version_two?(row:, **)
          row.is_a?(Hash) && row[:v].eql?(2)
        end

        def self.retire_legacy!(rows:, event:, **)
          rows.reject! do |item|
            !version_two?(row: item) && item[:task] == event[:task] && item[:focus] == event[:focus]
          end
        end

        def self.measurement_plan(existing:, fresh:, limit:, **)
          future = existing.select { |row| version_two?(row:) }
          future_ids = future.map { |row| row[:id] }
          return if fresh.any? { |row| version_two?(row:) || future_ids.include?(row[:id]) }
          return if future.size + fresh.size > limit

          ids = fresh.map { |row| row[:id] }
          rows = existing.reject { |row| ids.include?(row[:id]) } + fresh
          retained = rows.reject { |row| version_two?(row:) }.last(limit - future.size).map { |row| row[:id] }
          rows.select { |row| version_two?(row:) || retained.include?(row[:id]) }
        end

        def self.measurement?(row:, **)
          return false unless version_two?(row:) && row.keys.sort == MEASUREMENT.sort
          return false unless release_fields?(row:) && [true,
                                                        false].include?(row[:success]) && row[:source] == 'verified'
          return false unless row.values_at(:id, :reference, :approval, :implementation, :input, :occurrence,
                                            :observation, :consumption, :assessment).all? { |value| digest?(value:) }

          time = row[:at]
          time.is_a?(Numeric) && time.finite? && time >= 0
        end

        def self.preparation?(row:, **)
          return false unless version_two?(row:) && (PREPARATION - row.keys).empty?
          return false unless (row.keys - PREPARATION - [:method_evidence]).empty? && implementation_fields?(row:)
          return false unless row[:status] == 'prepared' && digest?(value: row[:goal_id])
          return false unless row.values_at(:question, :first_check).all?(String)
          return false if row[:method_evidence] && !digest?(value: row[:method_evidence])

          counts = row.values_at(:revision, :evidence_count, :attempts, :successes)
          counts.all? { |value| value.is_a?(Integer) && value.between?(0, (2**63) - 1) } &&
            row[:successes] <= row[:attempts]
        end

        def self.release_fields?(row:, **)
          row[:task] == 'release_review' && %w[upgrade rollback].include?(row[:focus]) &&
            implementation_fields?(row:)
        end

        def self.implementation_fields?(row:, **)
          provider = row[:provider]
          provider.is_a?(String) && provider.ascii_only? && provider.match?(/\A[A-Za-z0-9_.:-]{1,128}\z/) &&
            digest?(value: row[:implementation]) && row[:method] == row[:implementation]
        end

        def self.digest?(value:, **)
          value.is_a?(String) && value.ascii_only? && value.match?(/\A[0-9a-f]{64}\z/)
        end
      end
    end
  end
end
