# frozen_string_literal: true

require 'legion/logging/helper'
require 'securerandom'

module Legion
  module Gaia
    module Advisory
      # Keep provenance on the exact item that supplied the text. A turn item
      # belongs only to the original human message while it remains in history.
      module Selection
        include Legion::Logging::Helper

        class << self
          include Legion::Logging::Helper

          def traces_applied?(selected:, ids:, **)
            Array(selected[:sources]).all? do |source|
              next true unless source[:type].to_s == 'trace' && source[:field].to_s == 'context'

              !ids[:trace_ids].include?(source[:source_id]) || ids[:adjustment_ids].include?(source[:adjustment_id])
            end
          end

          def approved_turns(receipts:, current:, scope:, **)
            candidates = receipts.select { |row| row.slice(*scope.keys) == scope }
            return {} if candidates.empty?

            evidence = live_evidence(current: current, scope: scope)
            return {} unless evidence && evidence[:revision]

            approved = {}
            candidates.group_by { |row| row[:exchange_id] }.each do |exchange_id, group|
              next unless group.one? && exchange_id != current&.dig(:exchange_id)

              row = group.first
              next unless confirmed?(receipt: row, dialogue: evidence[:dialogue_scope])

              ids = replay_ids(receipt: row, evidence: evidence)
              approved[row[:advisory_id]] = { exchange_id: exchange_id, adjustment_ids: ids } if ids
            end
            approved
          end

          private

          def confirmed?(receipt:, dialogue:)
            return false unless receipt[:status] == 'pending' && !receipt[:teams_confirmation]
            return false unless dialogue && receipt[:dialogue_scope] == dialogue

            outcomes = Legion::Gaia::ResponseAttribution::DELIVERED_OUTCOMES
            return false unless outcomes.include?(receipt[:delivery_status])

            receipt.values_at(:advisory_id, :exchange_id, :response_id).all? do |id|
              Legion::Gaia::Mind::Store.valid_id?(value: id)
            end
          end

          def replay_ids(receipt:, evidence:)
            entries = Array(receipt.dig(:selected, :adjustments)).select do |item|
              item[:source].to_s == 'mind' && item[:lifetime].to_s == 'turn' && item[:replayable] != false
            end
            ids = entries.map { |item| item[:adjustment_id] }
            return if ids.empty? || ids != ids.uniq || (ids - Array(receipt[:adjustment_ids])).any?

            valid = entries.all? do |item|
              item[:scope] == receipt[:context_key] && item[:history_revision] == evidence[:revision] &&
                historical_item?(item: item, evidence: evidence)
            end
            ids if valid
          end

          def live_evidence(current:, scope:)
            active = Legion::Gaia.mind
            return unless active
            return active.replay_context(identity: scope[:identity], context_key: scope[:context_key]) unless current
            return unless current.dig(:selection, :agent_id) == Legion::Gaia.agent_id

            request = current.slice(:identity, :conversation_id, :exchange_id, :context_key)
            current.dig(:selection, :replay) if active.latest_request?(**request)
          end

          def historical_item?(item:, evidence:)
            case item[:field]
            when 'working_preference' then true
            when 'partner_priority'
              !item[:goal_id] || evidence[:priorities].include?(item.values_at(:goal_id, :revision))
            when 'context'
              item[:kind] == 'fact' && evidence[:fact_ids].include?(item[:fact_id])
            else false
            end
          end
        end

        def selected_provenance(advisory_id:, advisory:, slots:, identity:, conversation_id:, origins:, **)
          sources = slots.map do |slot|
            { type: slot[:type], source_id: slot[:source_id], domain: slot[:domain],
              source: slot[:source], advisory_type: slot[:advisory_type], field: :system_prompt }
          end
          adjustments = advisory.keys.map do |field|
            { adjustment_id: "#{advisory_id}:#{field}", field: field, identity: identity,
              lifetime: field == :system_prompt ? :profile : :turn,
              advisory_type: field == :context_window ? :context_injection : :partner_hint,
              conversation_id: conversation_id }.merge(origins.fetch(field))
          end
          { behavioral_synapse_ids: slots.filter_map { |slot| slot[:source_id] if slot[:type] == :synapse },
            trace_ids: slots.filter_map { |slot| slot[:source_id] if slot[:type] == :trace },
            adjustment_ids: adjustments.map { |adjustment| adjustment[:adjustment_id] },
            sources: sources, adjustments: adjustments }
        end

        def register_selection(advisory:, slots:, origins:, identity:, conversation_id:, exchange_id:, context:,
                               selection:, **)
          advisory_id = SecureRandom.uuid
          selected = selected_provenance(advisory_id: advisory_id, advisory: advisory, slots: slots,
                                         identity: identity, conversation_id: conversation_id, origins: origins)
          selected[:context_key] = context.fetch(:scope, 'global')
          history_revision = context.dig(:replay, :revision)
          directions = scoped_directions(context: context, slots: slots, prompt: advisory[:system_prompt])
          if directions.any?
            advisory[:partner_directives] = directions.each_with_index.map do |direction, index|
              id = "#{advisory_id}:working:#{index}"
              adjustment = direction.except(:text).merge(adjustment_id: id, source: :mind)
              adjustment[:history_revision] = history_revision if direction[:lifetime] == :turn
              selected[:adjustments] << adjustment
              selected[:adjustment_ids] << id
              { id: id, text: direction.fetch(:text) }
            end
          end
          if Array(context[:items]).any?
            advisory[:partner_context_items] = select_context(advisory_id: advisory_id, context: context,
                                                              selected: selected)
          end
          if advisory[:system_prompt] && selected[:behavioral_synapse_ids].empty?
            stable = Legion::Gaia::Mind::StandingProfile.pending_context(context:)
            if stable
              selection[:pending_revision] = selection_revision(advisory:, context: stable, slots:)
              selection[:context_key] ||= context[:scope]
            end
          end
          registered = Legion::Gaia::ResponseAttribution.register_advisory(
            advisory_id: advisory_id, identity: identity, conversation_id: conversation_id,
            exchange_id: exchange_id, selected: selected, dialogue_scope: context[:dialogue_scope], selection: selection
          )
          registered[:registered] ? advisory.merge(advisory_id: advisory_id, selected: selected) : {}
        end

        private

        # This is a selection, not a delivery receipt. An introduction or
        # notice is separate from substantive help for the current answer.
        def guidance_summary(advice:, **)
          selected = advice.fetch(:selected, {})
          profile = Array(selected[:sources]).count { |row| row[:field].to_s == 'system_prompt' }
          additions = Array(selected[:adjustments]).filter_map do |item|
            next unless item[:source] == :mind && item[:lifetime] == :turn

            item[:kind] || item[:field]
          end
          helpful = additions - Legion::Gaia::VisibleGrowth::PROMPTS.keys - ['withdrawal']
          reason = if advice.empty?
                     :no_authorized_context
                   elsif helpful.empty?
                     :no_new_check_or_relevant_history
                   else
                     :selected
                   end
          "reason=#{reason} profile_items=#{profile} profile_bytes=#{advice[:system_prompt].to_s.bytesize} " \
            "turn_items=#{helpful.size} added=#{additions.empty? ? :none : additions.join(',')}"
        end

        # A standing direction that did not fit in the profile can still
        # guide this answer. Keep it within the original directive budget,
        # defer to a turn override, and never repeat it on a later message.
        def scoped_directions(context:, slots:, prompt:)
          directions = context[:directives]
          return directions unless prompt && directions.any?

          represented = slots.filter_map { |slot| slot[:domain] if slot[:type] == :preference }
          active = directions.filter_map { |row| row[:domain] if row[:lifetime] == :turn }
          lines = prompt.lines(chomp: true)
          directions.filter_map do |row|
            next row unless row[:lifetime] == :profile
            next row if represented.include?(row[:domain]) && lines.include?(row[:text])
            next if active.include?(row[:domain])

            row.merge(lifetime: :turn, replayable: false)
          end
        end

        def select_context(advisory_id:, context:, selected:)
          context[:items].each_with_index.map do |item, index|
            id = "#{advisory_id}:context:#{index}"
            links = item.slice(:fact_id, :goal_id, :trace_id, :kind, :topic_key, :decision,
                               :support_key, :notice_id, :inquiry_digest)
            links[:requested] = true if item[:kind] == 'artifact'
            selected[:adjustments] << links.merge(
              adjustment_id: id, source: :mind, field: 'context', scope: context[:scope], lifetime: :turn,
              history_revision: context.dig(:replay, :revision),
              replayable: item[:kind] == 'fact'
            )
            selected[:adjustment_ids] << id
            if item[:kind] == 'trace'
              selected[:trace_ids] << item[:trace_id]
              selected[:sources] << {
                type: :trace, field: :context, source: :memory, source_id: item[:trace_id],
                domain: item[:domain], adjustment_id: id, advisory_type: :context_injection
              }
            end
            { id: id, text: item.fetch(:text), kind: item[:kind] }
          end
        end

        def partner_slots(identity:, conversation_id:, context:, tick:, **)
          return [] unless Legion::Gaia::BondRegistry.partner?(identity: identity)

          standing = Legion::Gaia::PartnerModel.build(
            identity: identity, traces: tick&.dig(:results, :memory_retrieval, :traces),
            preferences: context.fetch(:standing, context[:preferences]), context_key: context[:scope],
            conversation_id: conversation_id, task: context[:task]
          ) { |recent| append_turn_traces(context: context, traces: recent) }
          standing + Array(context[:profile])
        end

        def append_turn_traces(context:, traces:, **)
          return unless context[:items].is_a?(Array)
          return if context[:items].any? { |item| item[:kind] == 'withdrawal' }

          remaining = Legion::Settings[:gaia][:learning][:context][:max_recalled] - context[:items].size
          return unless remaining.positive?

          length = Legion::Settings[:gaia][:advisory][:max_content_length]
          traces.first(remaining).each do |trace|
            id = trace[:source_id].to_s
            next unless Legion::Gaia::Mind::Store.valid_id?(value: id)

            content = trace[:content]
            content = content.map { |key, value| "#{key}: #{value}" }.join(', ') if content.is_a?(Hash)
            text = content.to_s[0, length]
            next unless Legion::Extensions::Agentic::Defense::EpistemicVigilance.eligible_result?(text: text)

            context[:items] << { kind: 'trace', text: text, trace_id: id, domain: trace[:domain] }
          end
        end
      end
    end
  end
end
