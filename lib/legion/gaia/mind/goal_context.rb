# frozen_string_literal: true

require 'legion/extensions/agentic/self/initiative'
require 'legion/extensions/coldstart/helpers/imprint'
require 'legion/extensions/knowledge/helpers/local_reference'
require 'legion/extensions/mesh/helpers/registry'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Executive supplies only actionable needs. Self keeps its evidence,
      # outcome and veto checks. Local context breaks otherwise equal choices.
      class GoalContext
        include Legion::Logging::Helper

        def initialize(store:, owner:, scope:, support:, knowledge:, **)
          @store = store
          @owner = owner
          @scope = scope
          @support = support
          @knowledge = knowledge
        end

        def choose(agent_id:, identity:, generation:, needs:, history:, imprint:, **)
          unless [agent_id, identity, generation] == [@store.agent_id, @owner, @scope]
            return { status: :abstained, reason: :invalid_scope }
          end

          stage = Legion::Extensions::Coldstart::Helpers::Imprint.initiative_context(imprint: imprint)
          ranked = rank_needs(needs: needs)
          ranked = ranked.map { |need| order_methods(need: need, stage: stage[:calibration_state]) } if history.empty?
          Legion::Extensions::Agentic::Self.choose_initiative(
            agent_id: agent_id, identity: identity, generation: generation,
            needs: ranked, history: history, imprint: imprint
          )
        end

        # Rebuild the local choice on every read. Only a digest accompanies
        # the in-process lease, outside the model request and durable state.
        def plan(goal:, **)
          return unless goal

          fact = @knowledge.call[:facts].find { |row| row[:id] == goal[:need_id] }
          return unless fact

          revisions = matching_revisions(fact: fact)
          action = if revisions.any?
                     :review_reference
                   elsif available?(method: goal[:approach])
                     :check_capability
                   else
                     :prepare_locally
                   end
          { next_action: action, revision: @store.digest(parts: [@scope, goal[:id], action, revisions]) }
        end

        # Only the evidence, permissions and thresholds used in the current
        # selection count. Unrelated files and a new clock are not evidence.
        def eligibility_revision(goals:, reference_scope:, **)
          return if goals.any? { |row| row[:status] == 'active' }

          seen = goals.map { |goal| goal[:need_id] }
          approaches = Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::Pursuit::APPROACHES
          facts = @knowledge.call[:facts].select do |fact|
            approaches.key?(fact[:kind]) && !seen.include?(fact[:id])
          end
          return if facts.empty?

          agentic = Legion::Settings[:extensions][:agentic]
          policy = agentic[:executive][:goal_management].slice(
            :min_explicit_confidence, :min_inferred_confidence, :min_inferred_evidence, :candidate_limit, :max_waiting
          )
          options = facts.flat_map { |fact| approaches.fetch(fact[:kind]) }.uniq.sort
          available = options.select { |method| available?(method: method) }
          evidence = facts.map do |fact|
            [fact[:id], fact[:confidence], fact[:evidence_ids].sort, matching_revisions(fact: fact)]
          end
          @store.digest(parts: [@scope, reference_scope, evidence.sort_by(&:first), available, policy,
                                agentic[:self][:initiative], Legion::Settings[:gaia][:learning][:ask_for_confirmation]])
        end

        private

        def rank_needs(needs:)
          return needs if needs.size < 2

          facts = @knowledge.call[:facts].to_h { |row| [row[:id], row] }
          needs.each_with_index.sort_by do |need, position|
            supported = matching_revisions(fact: facts.fetch(need[:id])).any?
            [-need[:priority], supported ? 0 : 1, position]
          end.map(&:first)
        end

        def matching_revisions(fact:)
          @support.call(fact: fact).map { |candidate| candidate.fetch(:id) }.uniq.sort
        end

        def order_methods(need:, stage:)
          return need if need[:preferred_approach]

          options = need.fetch(:options)
          available, other = options.partition { |method| available?(method: method) }
          return need.merge(options: available + other) if available.any?

          if stage == :imprinting && Legion::Settings[:extensions][:coldstart][:enabled] == true &&
             Legion::Settings[:gaia][:learning][:ask_for_confirmation] == true
            questions = options & need.fetch(:clarifying_options, [])
            return need.merge(options: questions | options) if questions.any?
          end

          need
        end

        def available?(method:)
          return false unless Legion::Gaia.private_capability?(capability: :mesh)

          Legion::Extensions::Mesh::Helpers::Registry.instance.goal_capability(
            requester: @store.agent_id, capability: method
          )[:available]
        end
      end
    end
  end
end
