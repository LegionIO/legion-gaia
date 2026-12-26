# frozen_string_literal: true

require 'digest/sha2'
require 'legion/gaia/advisory/selection'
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
          current = @journal.get
          proposal = current.owners.dig(identity.to_s, :proposals, advisory_id.to_s)
          return unless !current.loading && proposal && proposal[:selection]

          copy(value: proposal[:selection].merge(proposal.slice(:conversation_id, :exchange_id)))
        end

        # The current proposal supplies fresh, already-scoped evidence for
        # all earlier messages in one inference. Only a confirmed delivery
        # can supply adjustment IDs. This lookup never consumes a receipt.
        def turn_contexts(identity:, conversation_id:, context_key:, current_advisory_id:, **)
          state = @journal.get.durable_owner(identity: identity)
          return {} unless state

          scope = { identity: identity, conversation_id: conversation_id, context_key: context_key }
          current = state[:proposals][current_advisory_id] if current_advisory_id
          return {} if current_advisory_id && (!current || current.slice(*scope.keys) != scope)

          limit = Legion::Settings[:gaia][:learning][:attribution][:max_recent_receipts]
          rows = state[:receipts].values.last(limit)
          approvals = Legion::Gaia::Advisory::Selection.approved_turns(receipts: rows, current: current, scope: scope)
          copy(value: approvals)
        end

        # A dirty or hydrating journal cannot prove retirement. Check only
        # the acknowledged owner's receipt or its existing tombstone.
        def question_retired?(identity:, advisory_id:, **)
          state = @journal.get.durable_owner(identity: identity.to_s)
          return false unless state && advisory_id

          receipt = state[:receipts][advisory_id]
          return receipt[:status] == 'completed' if receipt

          state[:tombstones].key?(reference_digest(identity: identity, value: advisory_id))
        end

        # Only the exact wording on a live proposal can leave the host. The
        # executor separately rechecks authorization and evidence freshness.
        def inquiry_selected?(identity:, conversation_id:, context_key:, advisory_id:, selection:, text:, **)
          snapshot = @journal.get
          return false if snapshot.loading || !text.is_a?(String) || !text.valid_encoding?

          proposal = snapshot.owners.dig(identity.to_s, :proposals, advisory_id)
          return false unless proposal&.dig(:dialogue_scope) && proposal.dig(:selection, :revision)
          return false unless proposal.dig(:selection, :agent_id) == Legion::Gaia.agent_id
          return false unless proposal[:context_key] == context_key && proposal[:conversation_id] == conversation_id

          prompt = visible_prompt(proposal: proposal)
          return false unless prompt && prompt == selection && prompt[:kind] == 'clarification'

          prompt[:decision] == 'hypothesis' && prompt[:inquiry_digest] == Digest::SHA256.hexdigest(text)
        end

        # Scope, dialogue and live prompt eligibility are checked separately.
        # An additional directive or source always needs the full selection digest.
        def onboarding_only?(identity:, advisory_id:, revision:, **)
          current = @journal.get
          return false if current.loading || !revision.is_a?(String)
          return false unless Legion::Gaia::ResponseAttribution::Journal::DIGEST.match?(revision)

          proposal = current.owners.dig(identity.to_s, :proposals, advisory_id.to_s)
          return false unless proposal&.dig(:selection, :revision) == revision

          prompt = visible_prompt(proposal: proposal)
          return false unless prompt && prompt[:kind] == 'onboarding'

          selected = proposal.fetch(:selected)
          selected[:adjustments] == [prompt] && selected[:adjustment_ids] == [prompt[:adjustment_id]] &&
            selected.values_at(:sources, :trace_ids, :behavioral_synapse_ids).all? { |rows| rows == [] }
        end

        def advisory_current?(advisory_id:, identity:, scope:, **)
          snapshot = @journal.get
          return false if snapshot.loading || scope.values.any?(&:nil?)

          state = snapshot.owners[identity.to_s]
          proposal = state&.dig(:proposals, advisory_id)
          return false unless proposal&.dig(:dialogue_scope)
          return false if receipt_rejection(identity: identity, state: state, advisory_id: advisory_id, applied: scope)

          prompt = copy(value: visible_prompt(proposal: proposal))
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
          state = @journal.get.durable_owner(identity: identity.to_s)
          return unless state

          pending = growth_rows(state: state, scope: scope).map { |row| [row[:advisory_id], row[:growth]] }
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
          current = @journal.get
          return false if current.loading
          return current.owners.dig(identity, :exposures)&.any? == true if identity

          current.owners.each_value.any? { |state| state[:exposures].any? }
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

        # The Mind's event marker makes a lost reply safe to retry. Acknowledge
        # only the copied ID, since the callback may deliver another response.
        def apply_exposures(identity: nil, **, &)
          snapshot = @journal.get
          owners = identity ? [identity] : snapshot.owners.keys
          owners.each do |owner|
            state = snapshot.durable_owner(identity: owner)
            next unless state

            state[:exposures].each do |id, status|
              next unless status == :queued
              break if Legion::Gaia::BondRegistry.blocked?(identity: owner)

              apply_exposure(owner: owner, row: state[:receipts].fetch(id), id: id, &)
            end
          end
        end

        private

        def apply_exposure(owner:, row:, id:)
          token = Object.new.freeze
          @journal.update do |current|
            state = current.durable_owner(identity: owner)
            return nil unless state && state[:exposures][id] == :queued && state[:receipts][id].equal?(row)

            current.publish(identity: owner, state: state.merge(exposures: state[:exposures].merge(id => token)))
          end
          begin
            applied = row[:status] != 'pending' || yield(owner, copy(value: row)) != false
          ensure
            @journal.update do |current|
              state = current.owners[owner]
              next current unless state&.dig(:exposures, id).equal?(token)

              queue = state[:exposures]
              remaining = applied ? queue.except(id) : queue.merge(id => :queued)
              current.publish(identity: owner, state: state.merge(exposures: remaining))
            end
          end
        end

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

        def retain_growth(state:, receipt:, growth:, limit:)
          return unless receipt[:dialogue_scope] && receipt[:behavioral_synapse_ids].include?(growth[:synapse_id])

          scope = receipt.slice(:conversation_id, :context_key, :dialogue_scope)
          rows = growth_rows(state: state, scope: scope)
          rows.each do |row|
            next unless row[:growth][:synapse_id] == growth[:synapse_id]

            state[:receipts][row[:advisory_id]] = row.except(:growth).freeze
          end
          return if rows.count { |row| row[:growth][:synapse_id] != growth[:synapse_id] } >= limit

          receipt[:growth] = copy(value: growth.slice(:synapse_id, :revision))
        end

        # Injection into a request never proves that the person saw a line.
        def visible_selection?(proposal:, applied:, ids:)
          return false unless Legion::Gaia::Advisory::Selection.traces_applied?(selected: proposal[:selected], ids: ids)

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

            state[:receipts][prompt[:notice_id]] = origin.except(:growth).freeze
          else
            state[:exposures] = state[:exposures].merge(receipt[:advisory_id] => :queued)
          end
          true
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
          state[:exposures] = ids.to_h { |id| [id, :queued] }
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
