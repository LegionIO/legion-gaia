# frozen_string_literal: true

require 'legion/extensions/agentic/social/initiative'
require 'legion/gaia/mind/clarification'
require 'legion/gaia/mind/learning_goal'
require 'legion/gaia/mind/withdrawal'
require 'legion/gaia/mind/input_evidence'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # The model proposes interpretations. The owner controls withdrawal and
      # the social policy controls whether to ask about a tentative reading.
      module Engagement
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::Clarification
        include Legion::Gaia::Mind::LearningGoal
        include Legion::Gaia::Mind::Withdrawal

        OFFLINE = %w[unavailable provider_error provider_missing disabled busy timeout invalid_output invalid_request
                     route_denied unsafe_transport output_too_large input_too_large].freeze
        SUMMARY = %w[interpreted ineligible offline partial].freeze
        DIGEST = /\A[0-9a-f]{64}\z/

        def note_turn(conversation:, token:, result:, evidence_ref: nil, occurred_at: nil, speaker: nil, **)
          thread = (@context[:last_inputs] ||= [])
          thread.reject! { |entry| entry[:conversation] == conversation }
          input = { conversation: conversation, id: token }
          input.merge!(evidence_ref: evidence_ref, occurred_at: occurred_at, speaker: speaker) if evidence_ref
          thread << input
          thread.shift(thread.length - 32) if thread.length > 32

          totals = @context[:understanding] ||= { interpreted: 0, fallback: 0 }
          status = (result&.dig(:status) || :offline).to_s
          totals[:status] = SUMMARY.include?(status) ? status : 'offline'
          totals[status == 'interpreted' ? :interpreted : :fallback] += 1
          reason = result&.dig(:reason).to_s
          totals[:reason] = OFFLINE.include?(reason) ? reason : nil
        end

        def onboard!(turn:, token:, conversation:, previous:, imprint:, reply: nil, identity: nil, **)
          retire_question(identity: identity) if identity && @context[:question_receipt]
          answered = answer_question!(turn: turn, conversation: conversation, reply: reply)
          return answered if turn[:withdrawal] || turn[:clarification] == 'withdrawn'
          return answered unless Legion::Settings[:extensions][:coldstart][:enabled] == true

          remember_prompt_scope(turn: turn)
          return answered unless Legion::Settings[:gaia][:learning][:show_milestones] == true
          return answered unless imprint[:observations_count] == previous[:observations_count] + 1

          if previous[:observations_count].zero? && imprint[:active]
            kind = 'onboarding'
          elsif previous[:active] && !imprint[:active] && @state.dig(:growth, :kind) != 'graduation'
            kind = 'graduation'
          else
            return answered
          end
          @state[:growth] = { kind: kind, input_id: token, delivered: false, context_key: @context[:key],
                              dialogue_scope: @state[:history_epoch] || @state[:generation] }
          answered
        end

        # A verified retry may arrive in a fresh process. Retain only the
        # admitted event and thread digests, never a second copy of its text.
        def retry_prompt_context(conversation_id:, exchange_id:, **)
          row = @context[:last_inputs]&.last
          return unless row && row[:prompt_scope] == (@state[:history_epoch] || @state[:generation])
          return unless row[:conversation] == thread(conversation_id: conversation_id)
          return unless row[:id] == @store.digest(parts: ['input', conversation_id, exchange_id])

          { input_id: row[:id], conversation: row[:conversation] }
        end

        def milestone(input_id:, **)
          return unless Legion::Settings[:gaia][:learning][:show_milestones] == true
          return unless Legion::Settings[:extensions][:coldstart][:enabled] == true

          row = @state[:growth]
          return unless row && !row[:delivered] && row[:input_id] == input_id && row[:context_key] == @context[:key]
          return unless row[:dialogue_scope] == (@state[:history_epoch] || @state[:generation])

          text = if row[:kind] == 'onboarding'
                   Legion::Gaia::VisibleGrowth.onboarding_frame(identity: @state[:owner])
                 else
                   Legion::Gaia::VisibleGrowth.graduation_acknowledgment(identity: @state[:owner])
                 end
          { kind: row[:kind], text: text }
        end

        def current_prompt?(item:, conversation:, input_id:, **)
          return false unless item[:scope] == @context[:key]

          last = @context[:last_inputs]&.last
          return false unless last && last[:conversation] == conversation && last[:id] == input_id
          return question_current?(item: item) if item[:kind] == 'clarification'
          return true if item[:kind] == 'growth'

          milestone(input_id: input_id)&.fetch(:kind) == item[:kind]
        end

        def record_exposure!(item:, conversation:, input_id:, reply:, **)
          return { recorded: false } unless current_prompt?(item: item, conversation: conversation, input_id: input_id)
          if item[:kind] == 'clarification'
            return record_question!(item: item, conversation: conversation, reply: reply)
          end

          @state[:growth][:delivered] = true
          { recorded: true }
        end

        private

        def clear_question!
          @context.delete(:question_receipt)
          @context.delete(:question)
        end

        def retire_question(identity:, **)
          link = @context[:question_receipt]
          if link[:inquiry_digest]
            item = Legion::Gaia::Mind::LearningGoal.pending_inquiry(context: @context)
            row = find_concept(item[:fact_id]) if item
            obsolete = !row || !current_inquiry(row: row)
          end
          retired = Legion::Gaia::ResponseAttribution.question_retired?(identity: identity,
                                                                        advisory_id: link[:advisory_id])
          return unless obsolete || retired

          clear_question!
          log.debug { "[gaia] action=retire_question reason=#{retired ? 'delivery_retired' : 'evidence_changed'}" }
        end

        def remember_prompt_scope(turn:)
          return if turn[:reaction] || turn[:clarification] || withdrawal_pending?

          @context[:last_inputs].last[:prompt_scope] = @state[:history_epoch] || @state[:generation]
        end

        def rotate_dialogue!(token)
          @state[:history_epoch] = @store.digest(parts: ['dialogue', @state[:generation], token])
          @state[:contexts].each { |scope| Array(scope[:last_inputs]).each { |row| row.delete(:human_proof) } }
          @context.delete(:dream_narrations)
          @context.delete(:domain_counts)
          initiative.invalidate!(token: token)
        end

        # An overlap on one common word does not establish that the person
        # changed back to a previous subject. A reference must have survived
        # the scoped relevance checks, or concern this exact human turn.
        def relevant?(row, turn)
          Array(turn[:relevant_ids]).include?(row[:id]) || row[:evidence_ids].include?(turn[:input_id])
        end

        def engagement_valid?
          return false if @context.key?(:work_epoch) && !digest?(@context[:work_epoch])
          return false unless valid_question? && valid_growth? && valid_holds?

          return false unless summary_valid?(@context[:understanding])

          rows = @context.fetch(:last_inputs, [])
          return false unless rows.is_a?(Array) && rows.size <= 32
          return false unless rows.all? { |row| valid_input?(row: row) }

          Legion::Extensions::Agentic::Social::Initiative.valid_history?(
            history: @context.fetch(:clarifications, []), now: (2**63) - 1
          )
        end

        def valid_input?(row:)
          row.is_a?(Hash) && digest?(row[:id]) && digest?(row[:conversation]) &&
            %i[prompt_scope human_proof].all? { |key| !row.key?(key) || digest?(row[key]) } &&
            Legion::Gaia::Mind::InputEvidence.valid?(row: row, owner: @state[:owner])
        end

        def valid_growth?
          row = @state[:growth]
          return true unless @state.key?(:growth)
          return false unless row.is_a?(Hash) && %w[onboarding graduation].include?(row[:kind])
          return false unless (row.keys - %i[context_key input_id kind dialogue_scope delivered]).empty?
          return false unless row[:context_key] == 'global' || digest?(row[:context_key])

          digest?(row[:input_id]) && digest?(row[:dialogue_scope]) && [false, true].include?(row[:delivered])
        end

        def digest?(value)
          value.is_a?(String) && value.ascii_only? && DIGEST.match?(value)
        end

        def summary_valid?(summary)
          return true if summary.nil?
          return false unless summary.is_a?(Hash) && SUMMARY.include?(summary[:status])
          return false if summary[:reason] && !OFFLINE.include?(summary[:reason])

          summary.values_at(:interpreted, :fallback).all? do |number|
            number.is_a?(Integer) && number.between?(0, @state[:observations])
          end
        end

        def antecedents(data, conversation)
          last = Array(@context[:last_inputs]).find { |row| row[:conversation] == conversation }
          return [] unless last

          event = data[:episodes].find { |row| row[:id] == last[:id] && row[:conversation] == conversation }
          Array(event&.dig(:fact_ids))
        end

        def topic_digest(row)
          canonical = row[:topic].unicode_normalize(:nfkc).downcase(:fold).gsub(/[[:space:]]+/, ' ').strip
          @store.digest(parts: [@scope, row[:kind], row[:scope], canonical])
        end

        def contact(row, event)
          events = @context[:clarifications] ||= []
          if event == 'withdrawn'
            events.reject! { |entry| entry[:event] == event }
            events << { event: event, at: Time.now.to_i }
          else
            events.reject! { |entry| entry[:id] == row[:id] && entry[:event] == event }
            events << { id: row[:id], domain: topic_digest(row), event: event, at: Time.now.to_i }
          end
          limit = Legion::Extensions::Agentic::Social::Initiative::MAX_HISTORY
          events.delete_at(events.index { |entry| entry[:event] != 'withdrawn' }) if events.size > limit
        end

        def revise_contacts(row, outcome)
          clear_question! if @context.dig(:question, :fact_id) == row[:id]
          @context.delete(:clarification_interest) if @context.dig(:clarification_interest, :fact_id) == row[:id]
          clear_reference_choice!(fact_id: row[:id]) unless outcome == 'confirmed'
          case outcome
          when 'corrected' then contact(row, 'corrected')
          when 'rejected' then contact(row, 'declined')
          when 'forgotten'
            @context[:clarifications]&.reject! { |entry| entry[:id] == row[:id] }
          end
        end

        def mark_pending(rows)
          rows.map do |row|
            row = row.except(:artifact).merge(paused: true) if row[:need_id] && initiative.paused?(goal: row)
            next row.merge(hold_capacity: true, paused: true) if suspended?(row[:id])

            held?(row[:id]) ? row.merge(forget_pending: true) : row
          end
        end

        def retain(id, row, field)
          return { recorded: false, reason: :unknown_request } unless row && held?(id)

          release_hold!(id)
          initiative.select_work
          { recorded: true, reason: :kept, field => row }
        end
      end
    end
  end
end
