# frozen_string_literal: true

require 'legion/gaia/visible_growth'
require 'legion/logging/helper'

module Legion
  module Gaia
    module ResponseAttribution
      # The private receipt is durable before the corresponding Mind write.
      # Rebuild the small work list from those receipts after a restart.
      module Exposures
        include Legion::Logging::Helper

        def selection_for(identity:, advisory_id:, **)
          @mutex.synchronize do
            proposal = @states.dig(identity.to_s, :proposals, advisory_id.to_s)
            next unless proposal && proposal[:selection]

            copy(value: proposal[:selection].merge(proposal.slice(:conversation_id, :exchange_id)))
          end
        end

        def advisory_current?(advisory_id:, identity:, scope:, **)
          prompt = @mutex.synchronize do
            return false if @hydration_failed || scope.values.any?(&:nil?)

            state = @states[identity.to_s]
            proposal = state&.dig(:proposals, advisory_id)
            return false unless proposal&.dig(:dialogue_scope)
            return false if receipt_rejection(identity: identity, state: state, advisory_id: advisory_id,
                                              applied: scope)

            copy(value: visible_prompt(proposal: proposal))
          end
          return true unless prompt

          if prompt[:kind] == 'growth'
            current = growth_prompt(identity: identity, **scope)
            return false unless current && current[:notice_id] == prompt[:notice_id]
          end
          block_given? && yield(prompt)
        end

        # Pending notices live on the completed feedback receipt which earned
        # them. Normal receipt compaction bounds their lifetime.
        def growth_prompt(identity:, conversation_id:, context_key:, dialogue_scope:, **)
          return unless dialogue_scope && conversation_id && Legion::Gaia::BondRegistry.partner?(identity: identity)
          return unless Legion::Settings[:gaia][:learning][:show_milestones] == true

          scope = { conversation_id: conversation_id, context_key: context_key, dialogue_scope: dialogue_scope }
          pending = @mutex.synchronize do
            state = @states[identity.to_s]
            return unless state && !state[:erased] && !@hydration_failed && @revision == @clean_revision

            growth_rows(state: state, scope: scope).map { |row| [row[:advisory_id], row[:growth]] }
          end
          return if pending.empty?

          behaviors = Legion::Gaia::BehavioralSynapse.all_for(identity: identity).to_h { |entry| [entry[:id], entry] }
          pending.each do |id, notice|
            behavior = behaviors[notice[:synapse_id]]
            next unless behavior && notice[:revision] == Legion::Gaia::VisibleGrowth.behavior_revision(entry: behavior)

            return growth_item(id: id, behavior: behavior)
          end
          nil
        end

        def exposure_pending?(identity: nil, **)
          @mutex.synchronize do
            !@hydration_failed && (identity ? @pending_exposures.key?(identity) : @pending_exposures.any?)
          end
        end

        def question_delivered?(identity:, response_id:, context_key:, dialogue_scope:, conversation_id:,
                                advisory_id:, exchange_id:, fact_id:, **)
          match = with_pending_delivery(identity: identity, response_id: response_id, context_key: context_key,
                                        dialogue_scope: dialogue_scope) do |row|
            next false unless row[:conversation_id] == conversation_id
            next false if advisory_id && row[:advisory_id] != advisory_id
            next false if exchange_id && row[:exchange_id] != exchange_id

            item = visible_prompt(proposal: row)
            item && item[:kind] == 'clarification' && item[:fact_id] == fact_id &&
              row[:visible_adjustment_ids] == [item[:adjustment_id]]
          end
          match == true
        end

        # Never hold the receipt mutex over a Mind read or write. A failed
        # write leaves the owner queued. The store's event marker makes
        # another attempt safe even if the prior commit lost its reply.
        def apply_exposures(identity: nil, **)
          owners = @mutex.synchronize { identity ? [identity] : @pending_exposures.keys }
          owners.each do |owner|
            next if Legion::Gaia::BondRegistry.blocked?(identity: owner)

            rows = @mutex.synchronize do
              return false if @hydration_failed || @revision != @clean_revision

              state = @states[owner]
              next [] unless state && !state[:erased]

              Array(@pending_exposures[owner]).filter_map do |id|
                row = state[:receipts][id]
                copy(value: row) if row && row[:status] == 'pending'
              end
            end
            rows.each { |row| yield(owner, row) }
            @mutex.synchronize { @pending_exposures.delete(owner) }
          end
        end

        private

        def growth_item(id:, behavior:)
          text = if behavior[:status] == 'dampened'
                   Legion::Gaia::VisibleGrowth::REVERTED
                 else
                   Legion::Gaia::VisibleGrowth::ADJUSTED
                 end
          { kind: 'growth', notice_id: id.dup, text: text }
        end

        def growth_rows(state:, scope:)
          state[:receipts].values.select do |row|
            row[:growth].is_a?(Hash) && row[:status] == 'completed' && correlated?(receipt: row, correlation: scope)
          end
        end

        def retain_growth(state:, receipt:, growth:)
          return unless receipt[:dialogue_scope] && receipt[:behavioral_synapse_ids].include?(growth[:synapse_id])

          scope = receipt.slice(:conversation_id, :context_key, :dialogue_scope)
          rows = growth_rows(state: state, scope: scope)
          rows.each { |row| row.delete(:growth) if row[:growth][:synapse_id] == growth[:synapse_id] }
          return if rows.count { |row| row[:growth] } >= Legion::Settings[:gaia][:advisory][:max_growth_frames]

          receipt[:growth] = copy(value: growth.slice(:synapse_id, :revision))
        end

        # Injection into a request never proves that the person saw a line.
        def visible_selection?(proposal:, applied:, ids:)
          visible = applied.fetch(:visible_adjustment_ids, [])
          id = visible_prompt(proposal: proposal)&.dig(:adjustment_id)
          if visible == []
            ids[:adjustment_ids].delete(id)
            return true
          end

          id && visible == [id] && ids[:adjustment_ids].include?(id)
        end

        def exposure_accepted?(state:, receipt:, applied:)
          visible = applied[:visible_adjustment_ids]
          return true unless visible&.any?

          receipt[:visible_adjustment_ids] = visible
          prompt = visible_prompt(proposal: receipt)
          if prompt[:kind] == 'growth'
            origin = state[:receipts][prompt[:notice_id]]
            scope = receipt.slice(:conversation_id, :context_key, :dialogue_scope)
            return false unless origin && origin[:growth] && correlated?(receipt: origin, correlation: scope)

            origin.delete(:growth)
          else
            queue_exposure(identity: receipt[:identity], state: state, id: receipt[:advisory_id])
          end
          true
        end

        def queue_exposure(identity:, state:, id:)
          pending = (@pending_exposures[identity.to_s] ||= [])
          pending.select! { |entry| state[:receipts].key?(entry) }
          pending << id
        end

        def index_exposures(identity:, state:)
          ids = state[:receipts].filter_map do |id, row|
            next unless row[:identity] == identity && row[:advisory_id] == id && row[:status] == 'pending'
            next unless Legion::Gaia::ResponseAttribution::DELIVERED_OUTCOMES.include?(row[:delivery_status])
            next unless row[:visible_adjustment_ids].is_a?(Array) && row[:visible_adjustment_ids].one?

            visible = row[:visible_adjustment_ids].first
            next unless Array(row[:adjustment_ids]).include?(visible)

            item = visible_prompt(proposal: row)
            id if item && item[:kind] != 'growth' && item[:adjustment_id] == visible
          end
          if ids.empty?
            @pending_exposures.delete(identity)
          else
            @pending_exposures[identity] = ids
          end
        end

        def visible_prompt(proposal:)
          Array(proposal.dig(:selected, :adjustments)).find do |row|
            row[:source].to_s == 'mind' && row[:field] == 'context' && row[:scope] == proposal[:context_key] &&
              Legion::Gaia::VisibleGrowth::PROMPTS.key?(row[:kind])
          end
        end
      end
    end
  end
end
