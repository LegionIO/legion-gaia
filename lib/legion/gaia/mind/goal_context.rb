# frozen_string_literal: true

require 'legion/extensions/agentic/attention/helpers/references'
require 'legion/extensions/agentic/executive/goal_management/helpers/pursuit'
require 'legion/extensions/agentic/learning/outcome_listener/helpers/initiative_attempts'
require 'legion/extensions/agentic/self/initiative'
require 'legion/extensions/apollo/helpers/reference_evidence'
require 'legion/extensions/apollo/runners/expertise'
require 'legion/extensions/coldstart/helpers/imprint'
require 'legion/extensions/knowledge/helpers/local_reference'
require 'legion/extensions/mesh/helpers/registry'
require 'legion/extensions/mind_growth/runners/analyzer'
require 'legion/extensions/mind_growth/runners/dream_ideation'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Executive supplies only actionable needs. Self keeps its evidence,
      # outcome and veto checks. Local context breaks otherwise equal choices.
      class GoalContext
        include Legion::Logging::Helper

        class << self
          include Legion::Logging::Helper

          # WorkCycle keeps the exact leased request. Only an admitted worker
          # reads these sources, outside the owner's reservation and commit.
          def work_requirements(store:, claim:, research:, **)
            return {} unless claim[:operation_id]

            input = claim.dig(:request, :input)
            return {} unless input.is_a?(Hash) && input[:need].is_a?(Hash)
            return {} unless input[:stage] == claim.dig(:step, :stage)

            if input[:stage] == 'plan'
              return research && claim[:next_action] == :review_reference ? { research_need: :approved_reference } : {}
            end
            return {} unless %w[work verify].include?(input[:stage])

            requirements = departure_check(requester: store.agent_id, capability: input[:approach],
                                           topic: input[:need][:topic])
            return requirements unless research
            return verification_research(claim: claim, requirements: requirements) if input[:stage] == 'verify'

            check = technical_question(need: input[:need])
            if !check && claim[:next_action] == :verify_installation
              question = 'What check would distinguish an installed integration from one configured for this task?'
              return requirements.merge(technical_question: question, technical_revision: claim[:context_revision])
            end
            return requirements unless check

            target = check.fetch(:receipts).slice(:runner_class, :function)
            requirements.merge(technical_question: check.fetch(:question), technical_target: target,
                               technical_revision: store.digest(parts: check))
          end

          # A failing capability may inform an existing task. The aggregate
          # cannot establish that this person used it or wanted a new goal.
          def technical_question(need:, **)
            source = Legion::Extensions::MindGrowth::Runners::DreamIdeation.dream_agenda_items(technical_only: true)
            return unless source[:success] && source[:measured]

            text = need.values_at(:topic, :value).join(' ')
            terms = Legion::Extensions::Agentic::Attention::Helpers::References.reference_cues(content: text)
            matches = source.fetch(:items).filter_map do |item|
              next unless item[:type] == :architectural_gap && item.dig(:content, :model) == :technical_execution

              check = item.fetch(:content)
              evidence = check.fetch(:evidence)
              next unless evidence[:evidence_ids]&.any? && relevant_failure?(evidence: evidence, terms: terms)

              { question: check.fetch(:question), receipts: evidence.slice(:runner_class, :function, :evidence_ids) }
            end
            matches.first if matches.one?
          end

          private

          def verification_research(claim:, requirements:, **)
            issue = claim[:research_issue]
            return requirements unless issue || requirements[:verification] || claim.dig(:step, :independent_review)

            requirements.merge(research_need: :independent_check)
          end

          def departure_check(requester:, capability:, topic:, **)
            return {} unless Legion::Gaia.private_capability?(capability: :mesh, additional: [:pursue])

            registry = Legion::Extensions::Mesh::Helpers::Registry.instance
            lookup = { requester: requester, capability: capability }
            transition = registry.goal_departure(**lookup)
            return {} unless transition

            digest = Legion::Extensions::Apollo::Helpers::ReferenceEvidence.topic_digest(topic: topic)
            risk = Legion::Extensions::Apollo::Runners::Expertise.departure_risk(
              transition: transition, topic_digest: digest, **lookup, &registry.method(:goal_departure)
            )
            return {} unless risk == { transition_id: transition.fetch(:transition_id), action: :verify_alternative }

            { verification: risk[:action], verification_revision: risk[:transition_id] }
          end

          # Match an operation and its owner separately. A common verb such
          # as "retrieve" by itself cannot select a different extension's work.
          def relevant_failure?(evidence:, terms:, **)
            refs = Legion::Extensions::Agentic::Attention::Helpers::References
            function = refs.reference_cues(content: evidence.fetch(:function))
            return false if function.empty? || (function - terms).any?

            name = evidence.fetch(:runner_class).delete_prefix('::').delete_prefix('Legion::Extensions::')
            segments = name.split('::') - ['Runners']
            words = segments.join(' ').gsub(/([a-z\d])([A-Z])/, '\1 \2')
            components = refs.reference_cues(content: words)
            (components - function).intersect?(terms)
          end
        end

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

          window = selection_history(history: history)
          return { status: :abstained, reason: :history_limit } if history.any? && window.empty?

          stage = Legion::Extensions::Coldstart::Helpers::Imprint.initiative_context(imprint: imprint)
          ranked = rank_needs(needs: needs)
          ranked = ranked.map { |need| order_methods(need: need, stage: stage[:calibration_state]) } if history.empty?
          decision = Legion::Extensions::Agentic::Self.choose_initiative(
            agent_id: agent_id, identity: identity, generation: generation,
            needs: ranked, history: window, imprint: imprint
          )
          return decision unless decision[:status] == :chosen

          need = ranked.find { |row| row[:id] == decision[:need_id] }
          revision = Legion::Extensions::MindGrowth::Runners::Analyzer.recommend_revision(
            need: need, decision: decision
          )
          candidate = revision[:candidate]
          return decision unless candidate
          # The scoring window cannot make a blocked approach untried.
          return decision unless supported_revision?(decision: decision, candidate: candidate, history: history)

          log.info do
            "[gaia] action=revise_approach need_id=#{decision[:need_id]} from=#{decision[:approach]} " \
              "to=#{candidate[:approach]} reason=revised_after_feedback"
          end
          decision.merge(approach: candidate[:approach], reason: :revised_after_feedback)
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
                   elsif (installation = installation_check(topic: fact[:topic]))
                     revisions << installation.fetch(:revision)
                     :verify_installation
                   else
                     :prepare_locally
                   end
          evidence = [@scope, goal[:id], action, revisions]
          evidence.concat(fact.values_at(:evidence_requirement, :review_requirement, :deliverable_requirement).compact)
          { next_action: action, revision: @store.digest(parts: evidence) }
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
            :min_explicit_confidence, :min_inferred_confidence, :min_inferred_evidence, :candidate_limit, :max_waiting,
            :max_prior_grades
          )
          options = facts.flat_map { |row| row.dig(:deliverable_requirement, :format) || approaches.fetch(row[:kind]) }
          available = options.uniq.sort.select { |method| available?(method: method) }
          evidence = facts.map { |fact| eligibility_evidence(fact: fact) }
          @store.digest(parts: [@scope, reference_scope, evidence.sort_by(&:first), available, policy,
                                agentic[:self][:initiative], agentic[:learning][:initiative_attempts],
                                Legion::Settings[:gaia][:learning][:ask_for_confirmation]])
        end

        # A reduced read window must keep each human judgment with its
        # attempt and verification. It never rewrites the stored evidence.
        def selection_history(history:, **)
          return history if history.empty?

          limits = Legion::Extensions::Agentic::Learning.settings[:initiative_attempts]
          input = limits.values_at(:input_limit, :report_limit).max
          limit = [Legion::Extensions::Agentic::Self.settings[:initiative][:max_history], input].min
          return history if history.size <= limit

          window = Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::Pursuit.bounded_history(
            history: history, limit: limit
          )
          log.debug do
            "[gaia] action=select_goal_history available=#{history.size} limit=#{limit} retained=#{window.size}"
          end
          window
        end

        private

        def installation_check(topic:)
          # Detect 0.2.7 rollout. Only an active local scanner can supply
          # this optional observation. Never load or run a scan for a goal.
          return unless defined?(Legion::Extensions::Detect::Helpers::EnvironmentChanges.current_for_goal)
          return unless Legion::Gaia.current_mind_store?(store: @store)
          return unless Legion::Gaia.private_capability?(capability: :pursue)
          return unless Legion::Gaia.memory_snapshot_scope(owner: @owner)

          source = Legion::Extensions::Detect::Helpers::EnvironmentChanges
          row = source.current_for_goal(agent_id: @store.agent_id, topic:)
          return unless row && row[:action] == :verify_installation

          row if Legion::Gaia.current_mind_store?(store: @store) && Legion::Gaia.memory_snapshot_scope(owner: @owner)
        end

        def eligibility_evidence(fact:, **)
          parts = [fact[:id], fact[:confidence], fact[:evidence_ids].sort, matching_revisions(fact: fact)]
          parts << fact[:support_ids].sort if fact.key?(:support_ids)
          parts
        end

        # A blocked draft leaves an attempt but no grade in Self's scores.
        # Check both approaches against Learning's scoped execution history.
        def supported_revision?(decision:, candidate:, history:, **)
          attempts = Legion::Extensions::Agentic::Learning::OutcomeListener::Helpers::InitiativeAttempts.replay(
            scope: decision[:scope], history: history, agent_id: @store.agent_id, identity: @owner, generation: @scope
          )
          local = attempts.select { |row| row[:domain] == decision[:domain] }
          return false if local.any? { |row| row[:approach] == candidate[:approach] }

          source = local.select { |row| row[:approach] == decision[:approach] }
          receipts = source.flat_map do |row|
            return false unless row.dig(:check, :success) == true && row.dig(:benefit, :success) == false

            [row[:check][:id], row[:benefit][:id]]
          end
          receipts.sort == candidate[:outcome_ids].sort
        end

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
