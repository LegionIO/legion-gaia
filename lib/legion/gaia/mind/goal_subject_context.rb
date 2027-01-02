# frozen_string_literal: true

module Legion
  module Gaia
    class Mind
      # The typed retained-question adapter stays separate from ordinary human
      # needs. It consumes only the source reader prepared outside a writer.
      module GoalSubjectContext
        def subject_eligibility_revision(goals:, reference_scope:, **)
          return if goals.any? { |row| row[:status] == 'active' }
          return unless @subjects.respond_to?(:detail)

          subjects = @subjects.call
          return if subjects.nil? || subjects.empty?

          details = subjects.map { |row| @subjects.detail(source: row[:subject]) }
          return unless subjects.zip(details).all? { |row, detail| detail && detail[:subject] == row[:subject] }

          evidence = subjects.zip(details).map do |row, detail|
            row.values_at(:subject, :question, :priority) + [detail[:revision]]
          end
          agentic = Legion::Settings[:extensions][:agentic]
          policy = agentic[:executive][:goal_management].slice(
            :min_explicit_confidence, :min_inferred_confidence, :min_inferred_evidence, :candidate_limit, :max_waiting,
            :max_prior_grades
          )
          @store.digest(parts: [@scope, reference_scope, evidence, [], policy,
                                agentic[:self][:initiative], agentic[:learning][:initiative_attempts],
                                Legion::Settings[:gaia][:learning][:ask_for_confirmation]])
        end

        def reference_fact(goal:, **)
          detail = subject_detail(goal: goal)
          return unless detail

          { id: goal[:need_id], topic: goal[:subject][:domain], value: detail[:question], cues: [detail[:question]] }
        end

        private

        def choose_questions(agent_id:, identity:, generation:, needs:, history:, window:, imprint:)
          ordinary, questions = needs.partition { |need| !system_question?(need: need) }
          stage = Legion::Extensions::Coldstart::Helpers::Imprint.initiative_context(imprint: imprint)
          ordinary = rank_needs(needs: ordinary)
          if history.empty?
            ordinary = ordinary.map do |need|
              order_methods(need: need, stage: stage[:calibration_state])
            end
          end
          decision = Legion::Extensions::Agentic::Self.choose_initiative(
            agent_id: agent_id, identity: identity, generation: generation,
            needs: ordinary, questions: questions, history: window, imprint: imprint
          )
          return decision unless decision[:status] == :chosen

          need = (ordinary + questions).find { |row| row[:id] == decision[:need_id] }
          return decision if system_question?(need: need)
          return decision unless need

          revision = Legion::Extensions::MindGrowth::Runners::Analyzer.recommend_revision(need: need,
                                                                                          decision: decision)
          candidate = revision[:candidate]
          return decision unless candidate && supported_revision?(decision: decision, candidate: candidate,
                                                                  history: history)

          decision.merge(approach: candidate[:approach], reason: :revised_after_feedback)
        end

        def subject_plan(goal:)
          fact = reference_fact(goal: goal)
          return unless fact

          detail = subject_detail(goal: goal)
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
          { next_action: action,
            revision: @store.digest(parts: [@scope, goal[:id], action, revisions, detail[:revision]]) }
        end

        def subject_detail(goal:)
          return unless typed_goal?(goal: goal)

          detail = @subjects.detail(source: goal[:subject])
          detail if detail && detail[:subject] == goal[:subject]
        end

        def typed_goal?(goal:)
          goal.is_a?(Hash) && goal[:subject].is_a?(Hash) && @subjects.respond_to?(:detail)
        end

        def system_question?(need:)
          need.is_a?(Hash) && need.values_at(:kind, :source, :explicit,
                                             :evidence_ids) == ['question', 'system', false, []] &&
            need[:subject].is_a?(Hash)
        end
      end
    end
  end
end
