# frozen_string_literal: true

require 'legion/extensions/agentic/self/initiative'
require 'legion/extensions/agentic/social/initiative'
require 'legion/gaia/mind/reference_choices'
require 'legion/gaia/visible_growth'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # One open decision per owner and context. Only the host can supply
      # a grant. A reply can change use of that grant, never create one.
      module Clarification
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::ReferenceChoices

        def clarification(turn:, conversation:, imprint:, **)
          return unless questions_enabled? && turn && @context[:knowledge] && !@context[:question]
          return if turn[:withdrawal] || turn[:reaction] || turn[:clarification]
          return if withdrawal_pending?

          candidates = question_candidates(turn: turn, conversation: conversation, active: imprint[:active])
          return if candidates.empty?

          choice = if imprint[:active]
                     select_question(candidates: candidates, imprint: imprint)
                   else
                     candidates.first
                   end
          return unless choice

          decision = choice[:supported] ? 'reference' : 'hypothesis'
          { kind: 'clarification', fact_id: choice[:id], topic_key: choice[:domain], decision: decision,
            support_key: choice[:support_key] }.compact.merge(question_content(candidate: choice))
        end

        def clarification_context(conversation:, reply:, **)
          question = @context[:question]
          match = matched_question(question: question, conversation: conversation, reply: reply)
          return unless match

          language = Legion::Settings[:extensions][:agentic][:language][:partner]
          attention = Legion::Settings[:extensions][:agentic][:attention][:references]
          budgets = [language[:max_prior], language[:max_continuation_references],
                     attention[:max_references], attention[:max_recent]]
          return unless budgets.all?(&:positive?)

          # An explicitly linked reply can arrive after an unrelated turn.
          # The delivered subject is the only antecedent in this request.
          fact = find_concept(question[:fact_id])
          prior = fact.slice(:id, :kind, :scope, :topic, :value, :source, :cues).merge(same_thread: true)
          prior[:reason] = fact[:reason] if match[:question] && fact[:source] == 'explicit'
          question.slice(:fact_id, :decision).merge(delivered: true, prior: prior, **match)
        end

        def record_question!(item:, conversation:, reply:, **)
          return { recorded: false } unless question_current?(item: item)

          row = find_concept(item[:fact_id])
          contact(row, 'asked')
          # Keep the existing reply digest for generic offers. A reviewed
          # inquiry can only match a response to that exact question.
          parts = [@scope, reply]
          parts << item[:inquiry_digest] if item[:inquiry_digest]
          @context[:question] = item.slice(:fact_id, :topic_key, :decision, :support_key).merge(
            conversation: conversation, reply: @store.digest(parts: parts),
            dialogue_scope: @state[:history_epoch] || @state[:generation]
          )
          @context[:question_receipt] = item.slice(:advisory_id, :inquiry_digest) if item[:advisory_id]
          { recorded: true }
        end

        def question_current?(item:, **)
          return false unless questions_enabled? && !@context[:question] && !withdrawal_pending?

          current_subject?(item: item)
        end

        private

        def questions_enabled?
          Legion::Settings[:gaia][:learning][:ask_for_confirmation] == true &&
            Legion::Settings[:extensions][:coldstart][:enabled] == true &&
            Legion::Settings[:extensions][:agentic][:language][:partner][:clarifications_enabled] == true &&
            Legion::Settings[:extensions][:agentic][:self][:initiative][:clarifications_enabled] == true
        end

        def question_candidates(turn:, conversation:, active:)
          hypotheses = Legion::Extensions::Agentic::Memory::PartnerKnowledge.hypotheses(
            state: @context[:knowledge], scope: @scope, turn: turn, conversation: conversation
          )
          # A generic question cannot identify one of several competing needs.
          rows = hypotheses.select { |row| row[:reason] == 'needs_confirmation' }
                           .map { |row| row.merge(supported: false, unresolved: true) }
          if active
            reference = reference_candidate(turn: turn)
            rows.unshift(reference) if reference
          end
          history = @context.fetch(:clarifications, [])
          subjects = current_clarification_subjects(turn: turn)
          rows.select do |row|
            next false unless %w[need opportunity preference].include?(row[:kind]) && relevant?(row, turn)
            next false unless row[:supported] || subjects[row[:kind] == 'preference'] == [row[:id]]
            next false if held?(row[:id]) || history.any? { |entry| entry[:id] == row[:id] && entry[:event] == 'asked' }

            Legion::Extensions::Agentic::Social::Initiative.evaluate(
              agent_id: @store.agent_id, identity: @state[:owner], hypothesis: row, history: history,
              enabled: true, now: Time.now.to_i
            )[:eligible]
          end
        end

        # The offer budget can be one. Check ambiguity before that budget
        # would hide another possible subject of the same yes/no question.
        def current_clarification_subjects(turn:)
          relevant = knowledge[:hypotheses].select do |item|
            %w[need opportunity preference].include?(item[:kind]) && relevant?(item, turn) && !held?(item[:id])
          end
          relevant.group_by { |item| item[:kind] == 'preference' }
                  .transform_values { |group| group.map { |item| item[:id] } }
        end

        def reference_candidate(turn:)
          return unless @context[:pursuit]

          goal = initiative.goals.find { |entry| entry[:status] == 'active' && !initiative.paused?(goal: entry) }
          return unless goal && goal[:need_id] != @context.dig(:reference_choice, :fact_id)

          # Unrelated needs do not compete for a question about an approved
          # reference. Two supported needs cannot share one generic reply.
          matching = knowledge[:facts].filter_map do |fact|
            next unless %w[need opportunity].include?(fact[:kind]) && relevant?(fact, turn)
            next if held?(fact[:id]) || @context.dig(:reference_choice, :fact_id) == fact[:id]

            key = support_key(fact: fact)
            [fact, key] if key
          end
          return unless matching.one?

          row, key = matching.first
          return unless row[:id] == goal[:need_id]

          row.merge(supported: true, unresolved: true, support_key: key, reason: 'reference_choice',
                    domain: topic_digest(row), relevance: 1.0, evidence_count: row[:evidence_ids].size)
        end

        def support_key(fact:, candidates: bootstrap_support(fact: fact))
          return if candidates.empty?

          keys = candidates.map { |row| row.values_at(:document_id, :id) }.sort
          @store.digest(parts: [@scope, fact[:id], keys])
        end

        def select_question(candidates:, imprint:)
          limit = Legion::Settings[:extensions][:agentic][:self][:initiative][:max_needs]
          options = candidates.first(limit).map do |row|
            row.slice(:id, :kind, :reason, :confidence, :relevance, :source, :evidence_ids, :supported, :unresolved)
               .merge(agent_id: @store.agent_id, identity: @state[:owner], scope: @scope)
          end
          selected = Legion::Extensions::Agentic::Self.choose_clarification(
            agent_id: @store.agent_id, identity: @state[:owner], generation: @scope,
            imprint: imprint, candidates: options
          )
          candidates.find { |row| row[:id] == selected[:id] } if selected[:status] == :selected
        end

        def question_text(candidate:)
          return Legion::Gaia::VisibleGrowth::REFERENCE_QUESTION if candidate[:supported]
          return Legion::Gaia::VisibleGrowth::PREFERENCE_QUESTION if candidate[:kind] == 'preference'

          Legion::Gaia::VisibleGrowth::NEED_QUESTION
        end

        def current_subject?(item:)
          row = find_concept(item[:fact_id])
          return false unless row && !held?(row[:id]) && topic_digest(row) == item[:topic_key]

          if item[:inquiry_digest]
            return false unless item[:decision] == 'hypothesis'

            return inquiry_question(row: row)&.fetch(:inquiry_digest) == item[:inquiry_digest]
          end
          return row[:reason] == 'needs_confirmation' if item[:decision] == 'hypothesis'
          return false unless item[:decision] == 'reference' && !row[:reason] && item[:support_key]

          candidates = bootstrap_support(fact: row)
          return false unless support_key(fact: row, candidates:) == item[:support_key]

          yield candidates if block_given?
          true
        end

        def matched_question(question:, conversation:, reply:, **, &)
          return unless question && questions_enabled? && question[:conversation] == conversation
          return unless Legion::Gaia::Mind::Store.valid_id?(value: reply)
          return unless question[:dialogue_scope] == (@state[:history_epoch] || @state[:generation])
          return unless current_subject?(item: question, &)
          return {} if question[:reply] == @store.digest(parts: [@scope, reply])

          inquiry_reply(question: question, reply: reply)
        end

        def answer_question!(turn:, conversation:, reply:)
          question = @context[:question]
          return unless question

          if turn[:withdrawal] || question[:dialogue_scope] != (@state[:history_epoch] || @state[:generation]) ||
             !current_subject?(item: question)
            clear_question!
            return
          end
          candidates = []
          return unless matched_question(question:, conversation:, reply:) { |rows| candidates = rows }

          answer = turn[:clarification]
          return unless %w[confirmed declined dismissed withdrawn].include?(answer)

          row = find_concept(question[:fact_id])
          clear_question!
          if %w[dismissed withdrawn].include?(answer)
            contact(row, answer)
          else
            record_choice!(question:, accepted: answer == 'confirmed', candidates:)
            contact(row, 'declined') if answer == 'declined'
          end
          true
        end

        def record_choice!(question:, accepted:, candidates:)
          if question[:decision] == 'reference'
            record_reference_choice!(question:, accepted:, candidates:)
          else
            # An answer to a question shows interest. Only independent human
            # evidence can corroborate a tentative interpretation.
            @context[:clarification_interest] = { fact_id: question[:fact_id], interested: accepted }
          end
        end

        def valid_interest?
          return true unless @context.key?(:clarification_interest)

          row = @context[:clarification_interest]
          row.is_a?(Hash) && row.size == 2 && digest?(row[:fact_id]) && [false, true].include?(row[:interested])
        end

        def valid_choice?
          return true unless @context.key?(:reference_choice)

          choice = @context[:reference_choice]
          return false unless choice.is_a?(Hash) && digest?(choice[:fact_id]) && digest?(choice[:support_key])

          (choice.keys - %i[fact_id support_key use_reference]).empty? && [true, false].include?(choice[:use_reference])
        end

        def valid_question?
          return false unless valid_choice? && valid_interest? && valid_declines?

          question = @context[:question]
          return true unless @context.key?(:question)
          return false unless question.is_a?(Hash) && %w[hypothesis reference].include?(question[:decision])

          fields = %i[fact_id topic_key decision support_key conversation reply dialogue_scope]
          return false unless (question.keys - fields).empty?
          return false if question[:decision] == 'reference' && !digest?(question[:support_key])
          return false if question[:decision] == 'hypothesis' && question.key?(:support_key)

          question.values_at(:fact_id, :topic_key, :conversation, :reply, :dialogue_scope).all? { |id| digest?(id) }
        end
      end
    end
  end
end
