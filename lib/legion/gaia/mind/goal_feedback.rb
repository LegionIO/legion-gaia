# frozen_string_literal: true

module Legion
  module Gaia
    class Mind
      # Resolve current source permissions for direct ratings and replies
      # to delivered drafts before starting a write transaction.
      module GoalFeedback
        private

        def prior_artifacts(identity:, metadata:, context_key:, dialogue:, comment: nil)
          links = metadata.values_at(:advisory_id, :in_reply_to, :response_exchange_id).compact
          return [] if links.empty? || !links.all? { |id| Legion::Gaia::Mind::Store.valid_id?(value: id) }

          # The current exchange identifies the new human event. Only the
          # explicit response exchange can identify the earlier delivery.
          Legion::Gaia::ResponseAttribution.delivered_goals(
            identity: identity, conversation_id: metadata[:conversation_id], context_key: context_key,
            dialogue_scope: dialogue, comment:, advisory_id: metadata[:advisory_id],
            in_reply_to: metadata[:in_reply_to], exchange_id: metadata[:response_exchange_id]
          )
        end

        # A confirmed earlier delivery must still match when the writer starts.
        def delivered_ratings(ratings:, **delivery)
          return {} if ratings.empty?

          ratings.slice(*prior_artifacts(**delivery))
        end

        # A linked rating can refer to work verified before the current source
        # policy. Authenticate only the referenced delivery before the writer.
        # No document text, verifier or caller-supplied authority enters the turn.
        def linked_ratings(identity:, project:, metadata:, content:, interpretation:)
          return {} unless %i[interpreted partial].include?(interpretation&.dig(:status))
          return {} unless metadata.values_at(:advisory_id, :in_reply_to, :response_exchange_id).any?

          minimum = Legion::Settings[:extensions][:agentic][:language][:partner][:min_action_confidence]
          ids = Array(interpretation.dig(:turn, :concepts)).filter_map do |row|
            next unless row[:kind] == 'goal' && row[:source] == 'explicit' && row[:confidence] >= minimum

            row[:ref] if %w[helpful unhelpful].include?(row[:action])
          end
          return {} if ids.empty?

          state = @store.read(identity:)
          profile = state && experience(state, project)
          return {} unless profile

          thread = profile.partnership.thread(conversation_id: metadata[:conversation_id])
          return {} if stale_view?(interpretation, profile.partnership, thread)

          dialogue = state[:history_epoch] || state[:generation]
          delivered = prior_artifacts(identity:, metadata:, context_key: profile.context[:key], dialogue:,
                                      comment: content)
          (ids & delivered).to_h do |id|
            [id, profile.partnership.feedback_sources(goal_id: id, checklist_only: true).slice(:current_sources)]
          end
        end

        # Read the source binding before the writer. Executive checks
        # that the same draft and receipts still exist at commit.
        def apply_goal_feedback(identity:, project:, goal_id:, outcome:, evidence_id:, confirm:)
          sources = {}
          prior = nil
          rating = %w[helpful unhelpful].include?(outcome)
          if rating || outcome == 'retry'
            previous = @store.read(identity:)
            current = previous && experience(previous, project)
            if current
              sources = current.partnership.feedback_sources(goal_id:)
              prior = { context_key: current.context[:key], through: previous[:observations] }
            end
          end
          receipt = @store.feedback(identity:, kind: 'goal', evidence_id:, outcome:, confirm:,
                                    project:) do |state, token|
            profile = experience(state, project)
            next { recorded: false, reason: :project_capacity } unless profile

            if rating && !profile.partnership.grade_sources_match?(goal_id:, **sources)
              next { recorded: false, reason: sources[:unsupported_sources] ? :unsupported_details : :missing_evidence }
            end

            result = profile.partnership.record_feedback(goal_id:, outcome:, token:, **sources)
            next result if result[:recorded] || !Legion::Gaia::Mind::FEEDBACK.include?(outcome)

            profile.agenda.conclude(goal_id: goal_id, kind: outcome, token: token)
          end
          if prior && receipt[:recorded] && (sources[:stale_sources] || receipt[:review_retry])
            discard_turns(identity:, **prior)
          end
          receipt.except(:review_retry)
        end
      end
    end
  end
end
