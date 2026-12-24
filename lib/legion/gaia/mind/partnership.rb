# frozen_string_literal: true

require 'legion/extensions/agentic/memory/partner_knowledge'
require 'legion/extensions/agentic/attention/helpers/references'
require 'legion/extensions/agentic/attention/settings'
require 'legion/extensions/agentic/language/settings'
require 'legion/extensions/agentic/executive/goal_management'
require 'legion/extensions/agentic/self/session'
require 'legion/extensions/agentic/homeostasis/metabolism/helpers/idle_budget'
require 'legion/extensions/agentic/defense/epistemic_vigilance'
require 'legion/gaia/mind/initiative'
require 'legion/gaia/mind/engagement'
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

        def initialize(store:, state:, context:, references: nil, **)
          @store = store
          @state = state
          @context = context
          @references = references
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
          return [] if rejected_reference?(fact: fact, candidates: candidates)

          candidates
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
          @store.digest(parts: [@scope, knowledge, *decisions])
        end

        def prior(conversation:, content:, **)
          return [] unless @context[:knowledge]

          language = Legion::Settings[:extensions][:agentic][:language][:partner]
          attention = Legion::Settings[:extensions][:agentic][:attention][:references]
          Legion::Extensions::Agentic::Language.validate_partner!(partner: language)
          Legion::Extensions::Agentic::Attention::Helpers::References.validate!(references: attention)
          limit = [language[:max_prior], attention[:max_references]].min
          return [] if limit.zero?

          data = knowledge
          recent_limit = [language[:max_continuation_references], attention[:max_recent]].min
          recent = antecedents(data, conversation).uniq
          recent = [] if recent.size > recent_limit
          nearby = ranked_references(data: data, content: content, recent: recent, limit: limit)
          return [] if nearby.empty?

          prior_rows(nearby, recent, limit, language[:max_value_bytes])
        end

        def learn(turn:, conversation:, token:, imprint:, delivered: [], **)
          language = Legion::Settings[:extensions][:agentic][:language][:partner]
          Legion::Extensions::Agentic::Language.validate_partner!(partner: language)
          concepts = process_removals(turn, language[:min_action_confidence])
          goals, claims = concepts.partition { |item| item[:kind] == 'goal' }
          references = Array(turn[:relevant_ids])
          return if concepts.empty? && references.empty? && !@context[:knowledge]

          claims = claims.filter_map { |item| scoped_claim(item) }
          changed = claims.any? { |item| %w[correct reject resolved].include?(item[:action]) }
          rotate_dialogue!(token) if turn[:withdrawal] || changed
          turn[:concepts] = claims
          @context[:knowledge] = Legion::Extensions::Agentic::Memory::PartnerKnowledge.observe(
            state: @context[:knowledge], scope: @scope, conversation:, turn:, evidence_id: token,
            held_ids: held_knowledge_ids
          )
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
          return unless @context[:knowledge]

          selected = initiative.select_work(imprint: imprint)
          revision = eligibility_revision
          @context[:eligibility_revision] = revision if revision
          @context.delete(:eligibility_revision) unless revision
          selected
        end

        def eligibility_revision(**)
          return unless @context[:knowledge] && !withdrawal_pending? && !@context[:work_due]
          return if @context[:pending_release_check]

          goal_context.eligibility_revision(goals: Array(@context.dig(:pursuit, :goals)),
                                            reference_scope: reference_scope)
        end

        def report(check_sources: false, **)
          evidence = knowledge
          records = @context[:pursuit] ? initiative.goals : []
          records = screen_sources(records: records, requested: check_sources ? nil : [])
          { concepts: mark_pending(evidence[:facts]), hypotheses: mark_pending(evidence[:hypotheses]),
            pursuits: mark_pending(records), understanding: @context[:understanding],
            selected_pursuit: records.find { |record| record[:status] == 'active' && !paused?(record) } }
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

        def revise(id:, outcome:, token:, replacement: nil, **)
          current = @context[:knowledge]
          candidate = find_concept(id)
          return { recorded: false, reason: :unknown_concept } unless current && candidate
          return retain(id, candidate, :concept) if outcome == 'kept'
          return { recorded: false, reason: :confirmation_required } if held?(id) && outcome != 'forgotten'
          return { recorded: false, reason: :invalid_replacement } if outcome == 'corrected' &&
                                                                      !safe_replacement?(replacement)

          changed = Legion::Extensions::Agentic::Memory::PartnerKnowledge.feedback(
            state: current, scope: @scope, id:, outcome:, evidence_id: token, replacement:, held_ids: held_knowledge_ids
          )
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

        def ranked_references(data:, content:, recent:, limit:)
          rows = (data[:facts] + data[:hypotheses]).reject { |row| held?(row[:id]) }.to_h { |row| [row[:id], row] }
          cues = Legion::Extensions::Agentic::Attention::Helpers::References.reference_cues(content: content)
          ids = Legion::Extensions::Agentic::Attention::Helpers::References.rank_references(
            candidates: rows.values, cues: cues, recent_ids: recent, limit: limit
          )
          ids.filter_map do |id|
            rows[id]&.slice(:id, :kind, :scope, :topic, :value, :source, :cues)&.merge(same_thread: recent.include?(id))
          end
        end

        def apply_feedback(goals, delivered, minimum, token)
          goals.each_with_index do |goal, index|
            next unless goal[:source] == 'explicit' && goal[:confidence] >= minimum
            next if %w[helpful unhelpful].include?(goal[:action]) && !delivered.include?(goal[:ref])

            record_feedback(goal_id: goal[:ref], outcome: goal[:action], token: @store.digest(parts: [token, index]))
          end
        end

        # A goal counts against the same disclosure budget as its source.
        # Truncation must not make an ambiguous "that one" unambiguous.
        def prior_rows(nearby, recent, limit, max_bytes)
          goal_limit = Legion::Settings[:gaia][:learning][:context][:max_prior_goals]
          goals = related_goals(nearby, max_bytes)
          count = [limit - goal_limit, 1].max
          rows = (nearby.first(count) + goals.first(goal_limit) + nearby.drop(count)).first(limit)
          related = goals.filter_map { |goal| goal[:id] if goal[:same_thread] }
          rows.each { |row| row[:same_thread] = false } unless ((recent + related) - rows.map { |row| row[:id] }).empty?
          rows
        end

        def related_goals(nearby, max_bytes)
          initiative.goals.reverse.filter_map do |goal|
            next unless %w[active ready].include?(goal[:status]) && !paused?(goal)

            need = nearby.find { |row| row[:id] == goal[:need_id] }
            next unless need

            objective = goal[:objective]
            label = objective.bytesize <= max_bytes ? objective : need[:value]
            need.merge(id: goal[:id], kind: 'goal', value: label)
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
