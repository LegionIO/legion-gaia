# frozen_string_literal: true

require 'legion/extensions/agentic/executive/goal_management/initiative'
require 'legion/extensions/agentic/homeostasis/metabolism/helpers/idle_budget'
require 'legion/extensions/agentic/learning/outcome_listener/helpers/initiative_attempts'
require 'legion/extensions/agentic/self/personality/helpers/trait_model'
require 'legion/gaia/mind/goal_context'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Bind one transaction's private evidence and the host's policy providers
      # to Executive. Human confirmation stays with the relationship.
      module Initiative
        include Legion::Logging::Helper

        # This view lasts for one owner transaction. Only a vote accepted
        # by Executive can change the contact's evidence receipt.
        attr_reader :benefit_token

        def decision(task:, options:, methods:, **)
          result = initiative.decision(task: task, options: options, methods: methods)
          return result unless result[:status] == :chosen

          action = goal_plan(goal_id: result[:goal_id]).fetch(:next_action)
          result = screen_sources(records: [result]).first if result[:requires_evidence] && result[:research]
          log.debug do
            "[gaia] action=choose_initiative scope=#{@context[:key]} goal_id=#{result[:goal_id]} " \
              "stage=#{result[:stage]} next_action=#{action}"
          end
          result.merge(next_action: result.fetch(:next_action, action))
        end

        # One owner snapshot, one Executive review. Only a plan with an
        # original reference grant requires a fresh binding check.
        def reviewed_goals(goal_ids:, **)
          return [] unless @context[:pursuit] && goal_ids.any?

          records = initiative.goal_reviews(goal_ids: goal_ids) do |goal:|
            current = goal_context.plan(goal: goal)
            current[:revision] if current && current[:next_action] == :review_reference
          end
          screen_sources(records:)
        end

        # A named source narrows the search to the requested documents.
        # Matching an approved passage can guide research but cannot satisfy
        # the requirement for a current, attributable tool receipt.
        def reference_cues(fact:, **)
          requirement = fact[:evidence_requirement]
          return [fact[:topic], *fact[:cues]].compact.uniq unless requirement

          labels = requirement.fetch(:references)
          labels.empty? ? [requirement.fetch(:source)] : labels
        end

        # Bind only the current need's admitted evidence. A later retraction
        # or correction cannot transfer these matches to a different subject.
        def reference_matches(**)
          current = report
          need = current.dig(:selected_pursuit, :need_id)
          fact = current[:concepts].find { |row| row[:id] == need }
          return unless fact

          query = @store.digest(parts: [@state[:owner], reference_scope, reference_cues(fact:)])
          matches = bootstrap_support(fact: fact).map { |item| item.slice(:document_id, :id).freeze }
          { query: query, matches: matches.freeze }
        end

        # A direct grade or retry of an invalid review needs current sources.
        # Replacing stale citations instead needs a confirmed rejected batch.
        def feedback_sources(goal_id:, **)
          return {} unless @context[:pursuit]

          goal = initiative.goals.find { |row| row[:id] == goal_id }
          return {} unless goal && goal[:status] == 'ready' && goal[:requires_evidence]
          return {} unless goal[:verified] || review_retry?(goal)

          sources = initiative.source_receipts(goal_ids: [goal_id])[goal_id]
          status = Legion::Gaia.citation_status(owner: @state[:owner], store: @store, sources:)
          return { stale_sources: sources } if goal[:verified] && status == :stale
          return { current_sources: sources } if status == :current

          {}
        end

        # The direct owner endpoint has no linked delivery. Confirm the
        # authorized batch still belongs to this goal at the point of use.
        def grade_sources_match?(goal_id:, current_sources: nil, **)
          return true unless @context[:pursuit]

          bound = initiative.source_receipts(goal_ids: [goal_id])[goal_id]
          !bound || (bound.any? && bound == current_sources)
        end

        def record_feedback(goal_id:, outcome:, token:, stale_sources: nil, current_sources: nil, **)
          if outcome == 'kept' && @context[:pursuit]
            goal = initiative.goals.find { |entry| entry[:id] == goal_id }
            return retain(goal_id, goal, :goal)
          end

          result = initiative.record_feedback(goal_id:, outcome:, token:, stale_sources:, current_sources:,
                                              select_next: Legion::Settings[:gaia][:learning][:enabled] == true)
          @benefit_token = token if result[:recorded] && %w[helpful unhelpful].include?(outcome)
          retire_reference_revision(token) if result[:recorded] && outcome == 'forgotten'
          retired = stale_sources || result[:review_retry] ||
                    %w[forgotten cancelled unhelpful resolved].include?(outcome)
          rotate_dialogue!(token) if result[:recorded] && retired
          result
        end

        # An unhelpful answer retires its draft. The verified attempt and
        # the human judgment remain linked in Executive's scoped history.
        # nil means access is paused. An empty list means no eligible votes.
        def approach_feedback(**)
          return [] unless @context[:pursuit]

          learning = Legion::Settings[:gaia][:learning]
          return unless learning[:enabled] && learning[:pursue_goals]

          providers = Legion::Settings[:extensions][:agentic]
          return if %i[executive learning self social].any? { |key| providers[key][:enabled] == false }

          history = goal_context.selection_history(history: initiative.history)
          return [] if history.empty?

          rated = rated_attempts(history: history)
          groups = rated.last(learning[:evidence][:max_outcomes]).group_by { |row| row[:approach] }
          groups.values.sort_by { |rows| -rows.last.dig(:benefit, :order) }.map do |rows|
            feedback_summary(approach: rows.first[:approach], outcomes: rows.map { |row| row.dig(:benefit, :success) })
          end
        end

        def reserve(now:, **)
          claim = initiative.reserve(now: now)
          return unless claim

          plan = goal_plan(goal_id: claim[:step][:goal_id])
          revision = plan.fetch(:revision)
          log.debug do
            "[gaia] action=reserve_initiative scope=#{@context[:key]} goal_id=#{claim[:step][:goal_id]} " \
              "stage=#{claim[:step][:stage]} next_action=#{plan[:next_action]} expires_at=#{claim[:expires_at]}"
          end
          claim.merge(context_revision: revision, next_action: plan.fetch(:next_action),
                      research_issue: open_research_issue(step: claim[:step], plan: plan))
        end

        def current?(claim:, now: Time.now.to_i, **)
          initiative.current?(claim: claim, now: now) && current_context?(claim: claim)
        end

        def finish(claim:, response:, now:, **)
          unless current_context?(claim: claim)
            log.debug { "[gaia] action=stage_initiative scope=#{@context[:key]} status=stale reason=context_changed" }
            return
          end

          result = initiative.finish(claim: claim, response: response, now: now)
          if result
            log.debug do
              "[gaia] action=stage_initiative scope=#{@context[:key]} goal_id=#{claim[:step][:goal_id]} " \
                "stage=#{claim[:step][:stage]} status=#{result[:status]} reason=#{result[:reason]} " \
                "next_due=#{@context[:work_due]}"
            end
          end
          result
        end

        private

        # Never consult a document service for unrelated conversation.
        def work_for_turn(turn:)
          records = initiative.goals.reject { |goal| paused?(goal) || replaced_draft?(turn:, goal:) }
          requested = [turn[:requested_goal_id], turn.dig(:direction, :ref)].compact
          screen_sources(records:, requested:)
        end

        def review_retry?(row)
          row[:requires_review] && row[:reason].to_s == 'invalid_review' && row[:next_action].to_s == 'retry'
        end

        def source_bound?(row:)
          row[:requires_evidence] && (row[:verified] || row[:research] || row[:stage] == 'verify' || review_retry?(row))
        end

        def screen_sources(records:, requested: nil)
          ids = records.filter_map do |row|
            next unless source_bound?(row:)

            row[:id] || row[:goal_id]
          end
          return records if ids.empty?

          visible = requested ? ids & requested : ids
          proofs = visible.empty? ? {} : initiative.source_receipts(goal_ids: visible)
          records.map do |row|
            id = row[:id] || row[:goal_id]
            next row unless ids.include?(id)

            status = Legion::Gaia.citation_status(owner: @state[:owner], store: @store, sources: proofs[id])
            next row if status == :current

            hidden = row.except(:artifact, :research, :next_action).merge(verified: false, source_status: 'withheld')
            hidden[:next_action] = :retry if status == :stale && row[:stage] == 'feedback' && !row[:review_status]
            next hidden unless row.key?(:research_turns)

            hidden.merge(research_status: 'withheld', research_turns: [], research_withheld: true)
          end
        end

        # A person can assess an earlier attempt after reviewing a later one.
        def rated_attempts(history:, **)
          attempts = Legion::Extensions::Agentic::Learning::OutcomeListener::Helpers::InitiativeAttempts.replay(
            scope: history.first.fetch(:scope), history: history, agent_id: @store.agent_id,
            identity: @state[:owner], generation: @scope
          )
          attempts.select { |row| row.dig(:check, :success) == true && row[:benefit] }
                  .sort_by { |row| row.dig(:benefit, :order) }
        end

        def feedback_summary(approach:, outcomes:, **)
          pattern = Legion::Extensions::Agentic::Self::Personality::Helpers::TraitModel.benefit_pattern(
            outcomes: outcomes
          )
          sample = outcomes.last(pattern.fetch(:observations))
          pattern.slice(:observations, :consistency).merge(
            approach: approach, helpful: sample.count(true), unhelpful: sample.count(false), latest_helpful: sample.last
          )
        end

        def retire_reference_revision(token)
          @context[:reference_epoch] = token
          @context.delete(:eligibility_revision)
        end

        def goal_context
          @goal_context ||= Legion::Gaia::Mind::GoalContext.new(
            store: @store, owner: @state.fetch(:owner), scope: @scope,
            support: method(:bootstrap_support), knowledge: method(:knowledge)
          )
        end

        def goal_plan(goal_id:)
          goal_context.plan(goal: initiative.goals.find { |goal| goal[:id] == goal_id })
        end

        def current_context?(claim:)
          return false unless claim.is_a?(Hash) && claim[:step].is_a?(Hash) && claim[:context_revision]

          plan = goal_plan(goal_id: claim[:step][:goal_id])
          plan && plan[:revision] == claim[:context_revision] && plan[:next_action] == claim[:next_action] &&
            open_research_issue(step: claim[:step], plan: plan) == claim[:research_issue]
        end

        # A review can reopen one disputed question only for the draft that
        # actually received the cited assessment. The verifier gets a fresh turn.
        def open_research_issue(step:, plan:, **)
          return unless step[:stage] == 'verify'

          revision = plan[:revision] if plan[:next_action] == :review_reference
          goal = initiative.goal_review(goal_id: step[:goal_id], reference_revision: revision)
          return unless goal && goal[:research_status] == 'recorded'

          tool = Legion::Extensions::Agentic::Executive::PLEXUS_REVIEW
          assessment = goal.fetch(:research_turns).reverse.find do |turn|
            turn[:stage] == 'work' && turn[:outcome] == 'drafted' && turn[:tool] == tool &&
              turn[:status] == 'observed' && turn[:provided_to].include?('work') && turn[:current_draft] &&
              %w[disagreement unresolved].include?(turn[:assessment])
          end
          assessment&.slice(:id, :assessment)
        end

        def initiative
          @initiative ||= Legion::Extensions::Agentic::Executive::GoalManagement::Initiative.new(
            owner: { agent_id: @store.agent_id, identity: @state.fetch(:owner), generation: @state.fetch(:generation) },
            context: @context, scope: @scope, knowledge: method(:knowledge),
            selector: goal_context.method(:choose),
            budget: Legion::Extensions::Agentic::Homeostasis::Metabolism::Helpers::IdleBudget.method(:idle_budget),
            imprint: -> { Legion::Gaia::Mind::Experience.imprint_for(state: @state) }
          )
        end
      end
    end
  end
end
