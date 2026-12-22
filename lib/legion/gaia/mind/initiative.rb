# frozen_string_literal: true

require 'legion/extensions/agentic/executive/goal_management/initiative'
require 'legion/extensions/agentic/homeostasis/metabolism/helpers/idle_budget'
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

          result.merge(next_action: goal_plan(goal_id: result[:goal_id]).fetch(:next_action))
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

        def reserve(now:, **)
          claim = initiative.reserve(now: now)
          return unless claim

          claim.merge(context_revision: goal_plan(goal_id: claim[:step][:goal_id]).fetch(:revision))
        end

        def current?(claim:, now: Time.now.to_i, **)
          initiative.current?(claim: claim, now: now) && current_context?(claim: claim)
        end

        def finish(claim:, response:, now:, **)
          return unless current_context?(claim: claim)

          initiative.finish(claim: claim, response: response, now: now)
        end

        private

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
