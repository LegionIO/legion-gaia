# frozen_string_literal: true

require 'legion/extensions/agentic/executive/goal_management/initiative'
require 'legion/extensions/agentic/homeostasis/metabolism/helpers/idle_budget'
require 'legion/extensions/agentic/self/initiative'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Bind one transaction's private evidence and the host's policy providers
      # to Executive. Human confirmation stays with the relationship.
      module Initiative
        include Legion::Logging::Helper

        def decision(task:, options:, methods:, **)
          initiative.decision(task: task, options: options, methods: methods)
        end

        def record_feedback(goal_id:, outcome:, token:, **)
          if outcome == 'kept' && @context[:pursuit]
            goal = initiative.goals.find { |entry| entry[:id] == goal_id }
            return retain(goal_id, goal, :goal)
          end

          result = initiative.record_feedback(goal_id: goal_id, outcome: outcome, token: token)
          rotate_dialogue!(token) if result[:recorded] && %w[forgotten cancelled unhelpful resolved].include?(outcome)
          result
        end

        def reserve(now:, **)
          initiative.reserve(now: now)
        end

        def current?(claim:, now: Time.now.to_i, **)
          initiative.current?(claim: claim, now: now)
        end

        def finish(claim:, response:, now:, **)
          initiative.finish(claim: claim, response: response, now: now)
        end

        private

        def initiative
          @initiative ||= Legion::Extensions::Agentic::Executive::GoalManagement::Initiative.new(
            owner: { agent_id: @store.agent_id, identity: @state.fetch(:owner), generation: @state.fetch(:generation) },
            context: @context, scope: @scope, knowledge: method(:knowledge),
            selector: Legion::Extensions::Agentic::Self.method(:choose_initiative),
            budget: Legion::Extensions::Agentic::Homeostasis::Metabolism::Helpers::IdleBudget.method(:idle_budget),
            imprint: -> { Legion::Gaia::Mind::Experience.imprint_for(state: @state) }
          )
        end
      end
    end
  end
end
