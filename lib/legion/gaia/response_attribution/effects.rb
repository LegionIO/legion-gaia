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
          current = @journal.get
          return [] if current.loading

          owners = identity ? [identity] : current.owners.keys
          owners.flat_map do |owner|
            state = current.owners[owner]
            next [] unless state && !state[:erased]

            rows = state[:receipts].values.select do |row|
              row[:identity] == owner && row[:status] == 'claimed' && row[:effects].is_a?(Hash)
            end
            rows.sort_by { |row| row.dig(:effects, :sequence) }.first(limit).map { |row| copy(value: row) }
          end
        end

        # Calibration and behavior destinations reject out-of-order sequence
        # numbers. A later plan must wait for an earlier claim in this dialogue.
        def feedback_ready?(receipt:, **)
          owner = receipt.fetch(:identity)
          return false if Legion::Gaia::BondRegistry.blocked?(identity: owner)

          plan = receipt.fetch(:effects)
          state = @journal.get.durable_owner(identity: owner)
          return false unless state && state[:receipts][receipt[:advisory_id]] == receipt
          return false if state[:planning].any? { |_, draft| draft[:sequence] < plan[:sequence] }

          state[:receipts].each_value.none? do |row|
            prior = row[:effects]
            prior && prior[:generation] == plan[:generation] && row[:dialogue_scope] == receipt[:dialogue_scope] &&
              prior[:sequence] < plan[:sequence]
          end
        end

        # A destination acknowledges its own stable key before we advance.
        # If this write fails, the same destination can recognize a retry.
        def checkpoint_feedback(receipt:, stage:, result:, store:, **)
          owner = receipt.fetch(:identity)
          return false if Legion::Gaia::BondRegistry.blocked?(identity: owner)

          id = receipt.fetch(:advisory_id)
          generation = @journal.get.generation
          change = @journal.update do |current|
            return false if current.loading || !current.generation.equal?(generation)

            state = current.owners[owner]
            row = state&.dig(:receipts, id)
            return false unless current_stage?(row: row, receipt: receipt, stage: stage)

            effects = row[:effects].merge(copy(value: result.slice(:score, :growth)))
            effects[:remaining] = effects[:remaining].drop(1)
            rows = state[:receipts].merge(id => row.merge(effects: effects).freeze)
            current.publish(identity: owner, state: state.merge(receipts: rows), changed: true)
          end
          receipt[:effects] = copy(value: change.owners.dig(owner, :receipts, id, :effects))
          persist_stage(receipt: receipt, store: store, stage: stage, change: change)
        end

        def status_for(identity:, **)
          state = @journal.get.owners[identity.to_s]
          return { pending: 0, uncertain: 0, completed: 0, retryable: 0 } unless state

          counts = state[:receipts].values.group_by { |receipt| receipt[:status] }
          claimed = Array(counts['claimed'])
          retryable = claimed.count { |row| row[:effects].is_a?(Hash) }
          { pending: Array(counts['pending']).size, uncertain: claimed.size - retryable, retryable: retryable,
            completed: Array(counts['completed']).size, erased: state[:erased] == true }
        end

        private

        def persist_stage(receipt:, store:, stage:, change:)
          start = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
          saved = with_log_context(:checkpoint_feedback) do
            persist(store: store, identity: receipt.fetch(:identity), change: change)
          end
          elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - start
          log.debug(conv_id: receipt[:conversation_id], exchange_id: receipt[:exchange_id]) do
            "action=feedback_checkpoint feedback_id=#{receipt[:feedback_id]} stage=#{stage} " \
              "saved=#{saved} remaining=#{receipt.dig(:effects, :remaining).length} duration_ms=#{elapsed.round(3)}"
          end
          saved
        end

        def current_stage?(row:, receipt:, stage:)
          row && row[:status] == 'claimed' && row[:feedback_id] == receipt[:feedback_id] &&
            row[:effects] == receipt[:effects] && row.dig(:effects, :remaining)&.first == stage
        end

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
