# frozen_string_literal: true

require 'legion/extensions/agentic/memory/partner_knowledge'
require 'legion/extensions/agentic/attention/helpers/references'
require 'legion/extensions/agentic/executive/goal_management'
require 'legion/extensions/agentic/self/session'
require 'legion/extensions/agentic/homeostasis/metabolism/helpers/idle_budget'
require 'legion/extensions/agentic/defense/epistemic_vigilance'
require 'legion/gaia/mind/initiative'
require 'legion/gaia/mind/engagement'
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

        def initialize(store:, state:, context:, **)
          @store = store
          @state = state
          @context = context
          @scope = store.digest(parts: ['partnership', state[:generation], state[:owner], context[:key]])
        end

        def scope(**)
          @scope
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

        # Human edits invalidate an extraction in flight. A tick updating
        # unrelated personality statistics does not invalidate the utterance.
        def revision(**)
          @store.digest(parts: [@scope, @context[:knowledge], @context[:preferences], @context[:pending_removals]])
        end

        def prior(conversation:, content:, **)
          return [] unless @context[:knowledge]

          data = knowledge
          recent = antecedents(data, conversation)
          rows = (data[:facts] + data[:hypotheses]).reject { |row| held?(row[:id]) }.to_h { |row| [row[:id], row] }
          cues = Legion::Extensions::Agentic::Attention::Helpers::References.reference_cues(content: content)
          ids = Legion::Extensions::Agentic::Attention::Helpers::References.rank_references(
            candidates: rows.values, cues: cues, recent_ids: recent, limit: 10
          )
          nearby = ids.filter_map do |id|
            rows[id]&.slice(:id, :kind, :scope, :topic, :value, :source, :cues)&.merge(same_thread: recent.include?(id))
          end
          return [] if nearby.empty?

          goals = related_goals(nearby)
          (nearby.first(6) + goals.first(4) + nearby.drop(6)).first(10)
        end

        def learn(turn:, conversation:, token:, imprint:, delivered: [], **)
          concepts = process_removals(turn)
          goals, claims = concepts.partition { |item| item[:kind] == 'goal' }
          references = Array(turn[:relevant_ids])
          return if concepts.empty? && references.empty? && !@context[:knowledge]

          claims = claims.filter_map { |item| scoped_claim(item) }
          changed = claims.any? { |item| %w[correct reject resolved].include?(item[:action]) }
          rotate_dialogue!(token) if turn[:withdrawal] || changed
          turn[:concepts] = claims
          @context[:knowledge] = Legion::Extensions::Agentic::Memory::PartnerKnowledge.observe(
            state: @context[:knowledge], scope: @scope, conversation: conversation, turn: turn, evidence_id: token
          )
          initiative.reconcile!
          goals.each_with_index do |goal, index|
            next unless goal[:source] == 'explicit' && goal[:confidence] >= 0.8

            next if %w[helpful unhelpful].include?(goal[:action]) && !delivered.include?(goal[:ref])

            record_feedback(goal_id: goal[:ref], outcome: goal[:action], token: @store.digest(parts: [token, index]))
          end
          initiative.select_work(imprint: imprint)
        end

        def refresh(imprint:, **)
          initiative.select_work(imprint: imprint) if @context[:knowledge]
        end

        def report(**)
          evidence = knowledge
          records = @context[:pursuit] ? initiative.goals : []
          { concepts: mark_pending(evidence[:facts]), hypotheses: mark_pending(evidence[:hypotheses]),
            pursuits: mark_pending(records), understanding: @context[:understanding],
            selected_pursuit: records.find { |record| record[:status] == 'active' && !paused?(record) } }
        end

        def recalled(turn:, conversation:, **)
          return { recall: [], artifacts: [] } unless @context[:knowledge] && turn

          artifacts = initiative.goals.reject { |goal| paused?(goal) }
          ids = Array(turn[:relevant_ids])
          direct = artifacts.filter_map { |goal| goal[:need_id] if ids.include?(goal[:id]) }
          query = turn.merge(relevant_ids: direct | ids)
          recall = Legion::Extensions::Agentic::Memory::PartnerKnowledge.recall(
            state: @context[:knowledge], scope: @scope, conversation: conversation, turn: query, limit: 6
          )
          eligible = recall.select { |row| relevant?(row, query) && !held?(row[:id]) }
          { recall: eligible, artifacts: artifacts }
        end

        def revise(id:, outcome:, token:, replacement: nil, **)
          current = @context[:knowledge]
          candidate = find_concept(id)
          return { recorded: false, reason: :unknown_concept } unless current && candidate
          return retain(id, candidate, :concept) if outcome == 'kept'
          return { recorded: false, reason: :confirmation_required } if held?(id) && outcome != 'forgotten'
          return { recorded: false, reason: :invalid_replacement } if outcome == 'corrected' &&
                                                                      !safe_replacement?(replacement)

          changed = Legion::Extensions::Agentic::Memory::PartnerKnowledge.feedback(
            state: current, scope: @scope, id: id, outcome: outcome, evidence_id: token, replacement: replacement
          )
          return { recorded: false, reason: :unchanged } if changed == current

          revise_contacts(candidate, outcome)
          rotate_dialogue!(token) if %w[forgotten rejected corrected].include?(outcome)
          @context[:pending_removals]&.delete(id)
          @context[:knowledge] = changed
          retire_preference(candidate) if %w[forgotten rejected corrected].include?(outcome)
          initiative.select_work
          revised = find_concept(id) || knowledge.values_at(:facts, :hypotheses).flatten.find do |fact|
            fact[:evidence_ids].include?(token)
          end
          { recorded: true, reason: outcome.to_sym, concept: revised }.compact
        end

        private

        def related_goals(nearby)
          initiative.goals.reverse.filter_map do |goal|
            next unless %w[active ready].include?(goal[:status]) && !paused?(goal)

            need = nearby.find { |row| row[:id] == goal[:need_id] }
            next unless need

            objective = goal[:objective]
            label = objective.bytesize <= 320 ? objective : need[:value]
            need.merge(id: goal[:id], kind: 'goal', value: label)
          end
        end

        def retire_preference(candidate)
          return unless candidate[:kind] == 'preference'

          @context[:preferences].reject! do |row|
            row[:domain] == candidate[:topic] && candidate[:evidence_ids].include?(row[:id])
          end
        end

        def safe_replacement?(value)
          Legion::Extensions::Agentic::Memory::PartnerKnowledge.valid_value?(value: value) &&
            Legion::Extensions::Agentic::Defense::EpistemicVigilance.safe_label?(text: value, max_bytes: 320)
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
