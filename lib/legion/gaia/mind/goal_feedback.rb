# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Resolve current source permissions for direct ratings and replies
      # to delivered drafts before starting a write transaction.
      module GoalFeedback
        include Legion::Logging::Helper

        private

        # A caller may repeat a prior answer to check authorship. Only the
        # comparison result can leave this block. It never becomes dialogue.
        def review_dialogue(frame:, identity:, state:, thread:, language:, partner:, clarification:, **)
          params = frame.metadata
          return if clarification || !block_given? || !params[:event_key] || frame.channel_id.to_s != 'api'

          anchor = partner.dialogue_anchor(conversation: thread)
          copied = nil
          recent = recent_dialogue(state:, thread:, params:, limits: language, anchor:) do |**bounds|
            rows = yield(**bounds)
            next rows unless bounds[:cold_human] && params[:in_reply_to]

            conversation_id = params[:conversation_id]
            context_key = anchor[:scope]
            dialogue_scope = state[:history_epoch] || state[:generation]
            response_id = params[:in_reply_to]
            case rows
            in [{ role: :assistant, content: String => reply, **nil }]
              copied = Legion::Gaia::ResponseAttribution.replay_comparison(
                identity:, conversation_id:, context_key:, dialogue_scope:, response_id:, reply:,
                limit: bounds[:max_bytes], comment: frame.content
              )
            in [] if language[:max_recent_messages] >= 2 && Legion::Gaia::ResponseAttribution.needs_rendered_pair?(
              identity:, conversation_id:, context_key:, dialogue_scope:, response_id:
            )
              pair = yield(max_messages: 2, max_bytes: bounds[:max_bytes])
              copied = rendered_pair_echo(pair:, state:, thread:, params:, anchor:, bytes: bounds[:max_bytes],
                                          comment: frame.content)
            else
              next rows
            end
            []
          end
          [recent, copied, anchor]
        end

        # The host's normal reader verifies the delivery and both message
        # signatures. Match the prompt again against this owner's last input.
        # Neither row can enter interpretation after a restart.
        def rendered_pair_echo(pair:, state:, thread:, params:, anchor:, bytes:, comment:, **)
          return unless pair in [{ role: :user, content: String => question, **nil },
                                 { role: :assistant, content: String => reply, **nil }]
          return unless [Encoding::UTF_8, Encoding::US_ASCII].include?(reply.encoding)
          return unless question.bytesize + reply.bytesize <= bytes && reply.valid_encoding? && !reply.strip.empty?
          return if resume_human(state:, thread:, params:, anchor:, bytes:) { [pair.first] }.empty?

          Legion::Extensions::Agentic::Language::PartnerInsights::Grounding.echo_match?(text: reply, comment:)
        end

        def prior_artifacts(identity:, metadata:, context_key:, dialogue:, comment: nil, require_spans: false)
          links = metadata.values_at(:advisory_id, :in_reply_to, :response_exchange_id).compact
          return [] if links.empty? || !links.all? { |id| Legion::Gaia::Mind::Store.valid_id?(value: id) }

          # The current exchange identifies the new human event. Only the
          # explicit response exchange can identify the earlier delivery.
          Legion::Gaia::ResponseAttribution.delivered_goals(
            identity: identity, conversation_id: metadata[:conversation_id], context_key: context_key,
            dialogue_scope: dialogue, comment:, require_spans:, advisory_id: metadata[:advisory_id],
            in_reply_to: metadata[:in_reply_to], exchange_id: metadata[:response_exchange_id]
          )
        end

        # A confirmed earlier delivery must still match when the writer starts.
        def delivered_ratings(ratings:, **delivery)
          return {} if ratings.empty?

          ratings.slice(*prior_artifacts(**delivery))
        end

        def reviewable_reply?(interpretation:, metadata:)
          return false unless %i[interpreted partial].include?(interpretation&.dig(:status))
          return false if interpretation[:assistant_echo]

          metadata.values_at(:advisory_id, :in_reply_to, :response_exchange_id).any?
        end

        # A linked rating can refer to work verified before the current source
        # policy. Authenticate only the referenced delivery before the writer.
        # No document text, verifier or caller-supplied authority enters the turn.
        def linked_ratings(identity:, project:, metadata:, content:, interpretation:)
          return {} unless reviewable_reply?(interpretation:, metadata:)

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
          require_spans = metadata[:cold_human] && metadata[:in_reply_to] && interpretation[:assistant_echo].nil?
          delivered = prior_artifacts(identity:, metadata:, context_key: profile.context[:key], dialogue:,
                                      comment: content, require_spans:)
          (ids & delivered).to_h do |id|
            [id, profile.partnership.feedback_sources(goal_id: id, linked_rating: true).slice(:current_sources)]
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
