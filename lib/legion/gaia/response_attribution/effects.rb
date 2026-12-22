# frozen_string_literal: true

require 'legion/gaia/tracker_persistence'
require 'legion/logging/helper'

module Legion
  module Gaia
    module ResponseAttribution
      # A claim made before effect tracking is intentionally uncertain. Only
      # a plan durably admitted by this journal can resume its remaining work.
      module Effects
        include Legion::Logging::Helper

        STAGES = %w[priority correction calibration behavior].freeze

        def pending_feedback(identity: nil, **)
          limit = Legion::Settings[:gaia][:learning][:attribution][:max_recent_receipts]
          @mutex.synchronize do
            return [] if @hydration_failed

            owners = identity ? [identity] : @states.keys
            owners.flat_map do |owner|
              state = @states[owner]
              next [] unless state && !state[:erased]

              rows = state[:receipts].values.select do |row|
                row[:identity] == owner && row[:status] == 'claimed' && row[:effects].is_a?(Hash)
              end
              rows.sort_by { |row| row.dig(:effects, :sequence) }.first(limit).map { |row| copy(value: row) }
            end
          end
        end

        # A destination acknowledges its own stable key before we advance.
        # If this write fails, the same destination can recognize a retry.
        def checkpoint_feedback(receipt:, stage:, result:, store:, **)
          owner = receipt.fetch(:identity)
          Legion::Gaia::TrackerPersistence.write_lock.synchronize do
            return false if Legion::Gaia::BondRegistry.blocked?(identity: owner)

            @mutex.synchronize do
              row = @states.dig(owner, :receipts, receipt[:advisory_id])
              return false unless row && row[:status] == 'claimed' && !@hydration_failed
              return false unless row[:feedback_id] == receipt[:feedback_id] && row[:effects] == receipt[:effects]
              return false unless row[:effects][:remaining].first == stage

              row[:effects].merge!(copy(value: result.slice(:score, :growth)))
              row[:effects][:remaining].shift
              receipt[:effects] = copy(value: row[:effects])
              changed!(state: @states.fetch(owner))
            end
            persist(store: store, identity: owner)
          end
        end

        def status_for(identity:, **)
          @mutex.synchronize do
            state = @states[identity.to_s]
            next { pending: 0, uncertain: 0, completed: 0, retryable: 0 } unless state

            counts = state[:receipts].values.group_by { |receipt| receipt[:status] }
            claimed = Array(counts['claimed'])
            retryable = claimed.count { |row| row[:effects].is_a?(Hash) }
            { pending: Array(counts['pending']).size, uncertain: claimed.size - retryable, retryable: retryable,
              completed: Array(counts['completed']).size, erased: state[:erased] == true }
          end
        end

        private

        def valid_effect_plan?(receipt:)
          return true unless receipt.key?(:effects)

          plan = receipt[:effects]
          return false unless receipt[:status] == 'claimed' && plan.is_a?(Hash)
          return false unless plan[:sequence].is_a?(Integer) && plan[:sequence].positive?
          return false unless %w[neutral positive negative correction].include?(plan[:feedback])
          return false unless valid_stages?(remaining: plan[:remaining])
          return false unless valid_effect_scope?(plan: plan)

          !plan.key?(:score) || (plan[:score].is_a?(Numeric) && plan[:score].between?(0, 1))
        end

        def valid_stages?(remaining:)
          return false unless remaining.is_a?(Array) && remaining.size <= STAGES.size

          STAGES.select { |stage| remaining.include?(stage) } == remaining
        end

        def valid_effect_scope?(plan:)
          return false unless plan[:types].is_a?(Array) && plan[:types].all?(String)
          return false unless plan[:exchange].is_a?(String) && !plan[:exchange].empty?

          plan.values_at(:id, :generation).all? do |id|
            id.is_a?(String) && id.ascii_only? && Legion::Gaia::ResponseAttribution::Journal::DIGEST.match?(id)
          end
        end
      end
    end
  end
end
