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

        def initialize(store:, owner:, scope:, references:, knowledge:, **)
          @store = store
          @owner = owner
          @scope = scope
          @references = references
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
          return [] unless @references

          cues = [fact[:topic], *fact[:cues]].uniq
          @references.call(owner: @owner, scope: @scope).filter_map do |reference|
            support = Legion::Extensions::Knowledge::Helpers::LocalReference.goal_support(
              scope: @scope, reference: reference, cues: cues
            )
            support&.fetch(:document_id)
          end.uniq.sort
        end

        def order_methods(need:, stage:)
          return need if need[:preferred_approach]

          options = need.fetch(:options)
          if stage == :imprinting && Legion::Settings[:gaia][:learning][:ask_for_confirmation] == true
            questions = options & need.fetch(:clarifying_options, [])
            return need.merge(options: questions | options) if questions.any?
          end

          available, other = options.partition { |method| available?(method: method) }
          need.merge(options: available + other)
        end

        def available?(method:)
          Legion::Extensions::Mesh::Helpers::Registry.instance.goal_capability(
            requester: @store.agent_id, capability: method
          )[:available]
        end
      end
    end
  end
end
