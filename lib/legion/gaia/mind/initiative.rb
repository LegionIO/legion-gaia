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

        def decision(task:, options:, methods:, **)
          result = initiative.decision(task: task, options: options, methods: methods)
          return result unless result[:status] == :chosen

          action = goal_plan(goal_id: result[:goal_id]).fetch(:next_action)
          log.debug do
            "[gaia] action=choose_initiative scope=#{@context[:key]} goal_id=#{result[:goal_id]} " \
              "stage=#{result[:stage]} next_action=#{action}"
          end
          result.merge(next_action: action)
        end

        def record_feedback(goal_id:, outcome:, token:, **)
          if outcome == 'kept' && @context[:pursuit]
            goal = initiative.goals.find { |entry| entry[:id] == goal_id }
            return retain(goal_id, goal, :goal)
          end

          result = initiative.record_feedback(goal_id: goal_id, outcome: outcome, token: token,
                                              select_next: Legion::Settings[:gaia][:learning][:enabled] == true)
          retire_reference_revision(token) if result[:recorded] && outcome == 'forgotten'
          rotate_dialogue!(token) if result[:recorded] && %w[forgotten cancelled unhelpful resolved].include?(outcome)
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
          claim.merge(context_revision: revision)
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

          goal_plan(goal_id: claim[:step][:goal_id])&.fetch(:revision) == claim[:context_revision]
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
