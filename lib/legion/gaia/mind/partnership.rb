# frozen_string_literal: true

require 'legion/extensions/agentic/memory/partner_knowledge'
require 'legion/extensions/agentic/language/settings'
require 'legion/extensions/agentic/executive/goal_management'
require 'legion/extensions/agentic/self/session'
require 'legion/extensions/agentic/homeostasis/metabolism/helpers/idle_budget'
require 'legion/extensions/agentic/defense/epistemic_vigilance'
require 'legion/gaia/mind/initiative'
require 'legion/gaia/mind/engagement'
require 'legion/gaia/mind/prior_context'
require 'legion/gaia/mind/evidence_learning'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # A short-lived view over one transaction's owner and project. Knowledge,
      # evidence, goal selection and leases have a single durable commit point.
      class Partnership
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::Initiative
        include Legion::Gaia::Mind::Engagement
        include Legion::Gaia::Mind::PriorContext
        include Legion::Gaia::Mind::EvidenceLearning

        public :current_subjects

        def initialize(store:, state:, context:, references: nil, subjects: nil, **)
          @store = store
          @state = state
          @context = context
          @references = references
          @subjects = subjects
          @scope = store.digest(parts: ['partnership', state[:generation], state[:owner], context[:key]])
        end

        def scope(**) = @scope

        def reference_scope(**)
          return @scope unless @context[:reference_epoch]

          @store.digest(parts: ['references', @scope, @context[:reference_epoch]])
        end

        def bootstrap_support(fact:, **)
          return [] unless @references && fact && !held?(fact[:id])

          candidates = @references.call(owner: @state[:owner], scope: reference_scope, cues: reference_cues(fact:))
          permitted_references(fact:, candidates:)
        end

        def valid?(**)
          return false unless engagement_valid?
          return true unless @context.key?(:knowledge) || @context.key?(:pursuit) ||
                             @context.key?(:budget) || @context.key?(:work_due)

          Legion::Extensions::Agentic::Memory::PartnerKnowledge.valid?(state: @context[:knowledge], scope: @scope) &&
            Legion::Extensions::Agentic::Homeostasis::Metabolism::Helpers::IdleBudget.valid_idle_budget?(
              state: @context[:budget], scope: @scope
            ) &&
            Legion::Extensions::Agentic::Executive::GoalManagement.valid_pursuit?(
              snapshot: @context[:pursuit], agent_id: @store.agent_id, identity: @state[:owner], generation: @scope
            )
        end

        def thread(conversation_id:, **)
          @store.digest(parts: [@state[:generation], @context[:key], conversation_id])
        end

        # An unrelated conversation can advance without replacing this referent.
        def dialogue_anchor(conversation:, **)
          entry = Array(@context[:last_inputs]).find { |row| row[:conversation] == conversation }
          return unless entry

          { scope: @context[:key], input_id: entry[:id], work_epoch: @context[:work_epoch],
            epoch: @state[:history_epoch] || @state[:generation] }.freeze
        end

        # Every edit to shared evidence invalidates a pending interpretation.
        # A mention in a different conversation changes only its referents
        # and replay markers. Keep the full history for owner-wide reviews.
        def revision(knowledge: @context[:knowledge], conversation: nil, **)
          if conversation && knowledge
            episodes = knowledge.fetch(:episodes).select { |row| row[:conversation] == conversation }
            knowledge = knowledge.except(:seen).merge(episodes:)
          end

          decisions = @context.values_at(:preferences, :pending_removals, :question, :reference_choice, :clarifications,
                                         :reference_epoch, :suspended_removals, :clarification_interest)
          decisions << @context[:reference_declines] if @context.key?(:reference_declines)
          @store.digest(parts: [@scope, knowledge, *decisions])
        end

        def learn(turn:, conversation:, token:, imprint:, delivered: [], evidence_ref: nil, occurred_at: nil,
                  speaker: nil, **)
          language = Legion::Settings[:extensions][:agentic][:language][:partner]
          Legion::Extensions::Agentic::Language.validate_partner!(partner: language)
          concepts = process_removals(turn, language[:min_action_confidence])
          goals, claims = concepts.partition { |item| item[:kind] == 'goal' }
          references = Array(turn[:relevant_ids])
          return if concepts.empty? && references.empty? && !@context[:knowledge]

          claims = claims.filter_map { |item| scoped_claim(item) }
          changed = observe_claims!(claims:, turn:, conversation:, token:, evidence_ref: evidence_ref,
                                    occurred_at: occurred_at, speaker: speaker)
          rotate_dialogue!(token) if turn[:withdrawal] || changed
          log.debug do
            "[gaia] action=stage_knowledge scope=#{@context[:key]} event_id=#{token} claims=#{claims.size} " \
              "goals=#{goals.size} references=#{references.size} revised=#{changed}"
          end
          connect_preferences!(token)
          initiative.reconcile!
          apply_feedback(goals, delivered, language[:min_action_confidence], token)
          refresh(imprint: imprint)
        end

        def refresh(imprint:, **)
          return unless @context[:knowledge] || subject_projection&.any?

          selected = initiative.select_work(imprint: imprint)
          revision = eligibility_revision
          @context[:eligibility_revision] = revision if revision
          @context.delete(:eligibility_revision) unless revision
          selected
        end

        def eligibility_revision(**)
          unless @subjects.respond_to?(:detail)
            return unless @context[:knowledge] && !withdrawal_pending? && !@context[:work_due]
            return if @context[:pending_release_check]

            return goal_context.eligibility_revision(goals: Array(@context.dig(:pursuit, :goals)),
                                                     reference_scope: reference_scope)
          end
          return if withdrawal_pending? || @context[:work_due] || @context[:pending_release_check]
          return unless @subjects.respond_to?(:detail) && subject_projection&.any?

          goal_context.subject_eligibility_revision(goals: Array(@context.dig(:pursuit, :goals)),
                                                    reference_scope: reference_scope)
        end

        def report(check_sources: false, include_questions: false, **, &on_wait)
          evidence = knowledge
          records = @context[:pursuit] ? initiative.goals(on_wait:) : []
          records = screen_sources(records: records, requested: check_sources ? nil : [])
          summary = { concepts: mark_pending(evidence[:facts]), hypotheses: mark_pending(evidence[:hypotheses]),
                      pursuits: mark_pending(records), understanding: @context[:understanding],
                      selected_pursuit: records.find do |record|
                        record[:status] == 'active' && !initiative.paused?(goal: record)
                      end }
          include_questions ? summary.merge(question_fields) : summary
        end

        # Memory resolves competing values and applies its confidence and
        # corroboration policy. A hold takes effect before deletion is confirmed.
        def standing_facts(**) = knowledge[:facts].reject { |row| held?(row[:id]) }

        def recalled(turn:, conversation:, **)
          return { recall: [], artifacts: [] } unless @context[:knowledge] && turn

          artifacts = work_for_turn(turn:)
          ids = Array(turn[:relevant_ids])
          direct = artifacts.filter_map { |goal| goal[:need_id] if ids.include?(goal[:id]) }
          query = turn.merge(relevant_ids: direct | ids)
          recall = Legion::Extensions::Agentic::Memory::PartnerKnowledge.recall(
            state: @context[:knowledge], scope: @scope, conversation: conversation, turn: query,
            limit: Legion::Settings[:gaia][:learning][:context][:max_recalled]
          )
          eligible = recall.select { |row| relevant?(row, query) && !held?(row[:id]) }
          log.debug do
            "[gaia] action=recall scope=#{@context[:key]} candidates=#{recall.size} relevant=#{eligible.size} " \
              "goals=#{artifacts.size} references=#{ids.size}"
          end
          { recall: eligible, artifacts: artifacts }
        end

        def revise(id:, outcome:, token:, replacement: nil, evidence_ref: nil, **)
          current = @context[:knowledge]
          candidate = find_concept(id)
          return { recorded: false, reason: :unknown_concept } unless current && candidate
          return retain(id, candidate, :concept) if outcome == 'kept'
          return { recorded: false, reason: :confirmation_required } if held?(id) && outcome != 'forgotten'
          return { recorded: false, reason: :invalid_replacement } if outcome == 'corrected' &&
                                                                      !safe_replacement?(replacement)

          changed = feedback_knowledge(current:, id:, outcome:, token:, replacement:, evidence_ref:)
          return { recorded: false, reason: :unchanged } if changed == current

          revise_contacts(candidate, outcome)
          retire_reference_revision(token) if outcome == 'forgotten'
          if %w[forgotten rejected corrected].include?(outcome)
            rotate_dialogue!(token)
            retire_preference(candidate)
          end
          release_hold!(id)
          @context[:knowledge] = changed
          if Legion::Settings[:gaia][:learning][:enabled] == true
            initiative.select_work
          else
            initiative.reconcile!
          end
          revised = find_concept(id) || knowledge.values_at(:facts, :hypotheses).flatten.find do |fact|
            fact[:evidence_ids].include?(token)
          end
          { recorded: true, reason: outcome.to_sym, concept: revised }.compact
        end

        private

        def subject_projection
          @subject_projection ||= @subjects&.call
        end

        def apply_feedback(goals, delivered, minimum, token)
          goals.each_with_index do |goal, index|
            next unless goal[:source] == 'explicit' && goal[:confidence] >= minimum

            proof = {}
            if %w[helpful unhelpful].include?(goal[:action])
              next unless delivered.include?(goal[:ref])

              proof = delivered.fetch(goal[:ref]) if delivered.is_a?(Hash)
            end
            record_feedback(goal_id: goal[:ref], outcome: goal[:action],
                            token: @store.digest(parts: [token, index]), **proof)
          end
        end

        def safe_replacement?(value)
          language = Legion::Settings[:extensions][:agentic][:language][:partner]
          Legion::Extensions::Agentic::Language.validate_partner!(partner: language)
          limit = language[:max_value_bytes]
          Legion::Extensions::Agentic::Memory::PartnerKnowledge.valid_value?(value: value) &&
            Legion::Extensions::Agentic::Defense::EpistemicVigilance.safe_label?(text: value, max_bytes: limit)
        end

        def find_concept(id)
          knowledge.values_at(:facts, :hypotheses).flatten.find { |fact| fact[:id] == id }
        end

        def knowledge
          Legion::Extensions::Agentic::Memory::PartnerKnowledge.review(state: @context[:knowledge], scope: @scope)
        end

        # Only a trusted adapter supplies a project. A model cannot broaden a
        # project conversation to a personal assertion or name another project.
        def scoped_claim(item)
          return item.merge(scope: 'project') if @context[:key] != 'global' && item[:scope] == 'standing'

          item unless @context[:key] == 'global' && item[:scope] == 'project'
        end
      end
    end
  end
end
