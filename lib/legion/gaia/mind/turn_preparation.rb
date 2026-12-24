# frozen_string_literal: true

require 'legion/extensions/agentic/language/partner_insights'
require 'legion/extensions/agentic/language/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      module TurnPreparation
        include Legion::Logging::Helper

        def prepare_turn(frame:, identity:, conversation:, exchange:, previous_response: nil, **, &)
          params = frame.metadata
          unless valid_turn?(identity, conversation, exchange, params[:project])
            log.debug { '[gaia] action=interpret_turn status=skipped reason=invalid_scope' }
            return
          end
          unless valid_event_key?(params[:event_key])
            log.debug(conv_id: conversation, exchange_id: exchange) do
              '[gaia] action=interpret_turn status=skipped reason=invalid_event_key'
            end
            return
          end

          language = Legion::Settings[:extensions][:agentic][:language][:partner]
          Legion::Extensions::Agentic::Language.validate_partner!(partner: language)
          limit = language[:max_input_bytes]
          content = frame.content
          reason = interpretation_skip_reason(content: content, limit: limit, identity: identity,
                                              conversation: conversation, exchange: exchange, params: params)
          unless reason
            recover_exposures(identity: identity)
            state = @store.read(identity: identity, empty: true)
            profile = experience(state, params[:project]) if state
            partner = profile&.partnership
            reason = state ? :project_capacity : :state_unavailable unless partner
          end
          if reason
            log.debug(conv_id: conversation, exchange_id: exchange) do
              bytes = content.is_a?(String) ? content.bytesize : :unknown
              "[gaia] action=interpret_turn status=skipped reason=#{reason} input_bytes=#{bytes} limit=#{limit}"
            end
            return
          end

          build_turn_view(frame: frame, identity: identity, state: state, conversation: conversation,
                          profile: profile, previous_response: previous_response, language: language, &)
        end

        def dialogue_current?(identity:, view:, **)
          anchor = view[:dialogue_anchor]
          return true unless anchor

          state = @store.read(identity: identity)
          context = state && state[:contexts].find { |row| row[:key] == anchor[:scope] }
          return false unless context

          partner = work_partnership(store: @store, state: state, context: context)
          partner.dialogue_anchor(conversation: view[:conversation]) == anchor
        end

        private

        def build_turn_view(frame:, identity:, state:, conversation:, profile:, previous_response:, language:, **, &)
          params = frame.metadata
          partner = profile.partnership
          thread = partner.thread(conversation_id: conversation)
          clarification = linked_question(identity: identity, profile: profile, thread: thread,
                                          conversation: conversation, state: state, params: params)
          prior = if clarification
                    [clarification.delete(:prior)]
                  else
                    partner.prior(conversation: thread, content: frame.content)
                  end
          if !clarification && block_given? && params[:event_key] && frame.channel_id.to_s == 'api'
            anchor = partner.dialogue_anchor(conversation: thread)
            recent = recent_dialogue(state: state, thread: thread, params: params, limits: language, anchor: anchor, &)
          end
          reader = Legion::Extensions::Agentic::Language::PartnerInsights.new(
            content: frame.content, prior: prior, recent_turns: recent || [],
            domain: params[:domain], content_type: frame.content_type,
            previous_response: params[:in_reply_to] && previous_response, source_type: :human_direct,
            project_context: !params[:project].nil?, clarification: clarification
          )
          immediate = immediate_interpretation?(reader:, params:, previous_response:, recent:, identity:, profile:,
                                                state:)
          view = { reader: reader, revision: partner.revision, conversation: thread, immediate: immediate }
          view[:dialogue_anchor] = anchor if recent&.any?
          view
        end

        # A link can be ordinary conversation. Resolve changes to remembered
        # evidence and feedback on an actual delivered artifact before replying.
        def immediate_interpretation?(reader:, params:, previous_response:, recent:, identity:, profile:, state:, **)
          return true if params[:corrected_constraint] || reader.requires_current_reply?
          return true if params[:in_reply_to] && !previous_response && !recent&.any?

          prior_artifacts(identity: identity, metadata: params, context_key: profile.context[:key],
                          dialogue: state[:history_epoch] || state[:generation]).any?
        end

        # Only the host can supply dialogue, and only for human turns we already
        # admitted here. The cache contains input digests, never a second transcript.
        def recent_dialogue(state:, thread:, params:, limits:, anchor:, **)
          count, bytes = limits.values_at(:max_recent_messages, :max_recent_bytes)
          if anchor && count.positive? && bytes.positive?
            previous = admitted_inputs(state: state, thread: thread,
                                       count: count)
          end
          requested = previous && previous.first&.dig(:input_id) == anchor[:input_id]
          rows = requested ? yield(max_messages: count, max_bytes: bytes) : []
          offered = rows.is_a?(Array) ? rows.size : 0
          accepted = if offered.between?(1, count)
                       matching_dialogue(rows: rows, previous: previous, project: params[:project], bytes: bytes)
                     else
                       []
                     end
          log.debug(conv_id: params[:conversation_id], exchange_id: params[:exchange_id]) do
            "[gaia] action=dialogue_context prior_contact=#{!anchor.nil?} requested=#{requested == true} " \
              "offered=#{offered} matched=#{accepted.size} " \
              "max_messages=#{count} max_bytes=#{bytes}"
          end
          accepted
        end

        def admitted_inputs(state:, thread:, count:, **)
          epoch = state[:history_epoch] || state[:generation]
          admitted = @turns.get.filter_map do |key, turn|
            next unless key.first == state[:owner] && turn[:conversation] == thread
            next unless turn[:dialogue_scope] == epoch && current_turn?(state: state, turn: turn)

            turn
          end
          admitted.max_by(count) { |turn| turn[:observations] }
        end

        # Keep a contiguous suffix. Unrecognized history cannot be spliced
        # into the middle of the most recent exchange.
        def matching_dialogue(rows:, previous:, project:, bytes:, **)
          start = rows.size
          index = 0
          rows.reverse_each.with_index do |row, offset|
            break unless row.is_a?(Hash) && %i[user assistant].include?(row[:role])

            content = row[:content]
            break unless content.is_a?(String) && content.valid_encoding? && content.bytesize.between?(1, bytes)

            bytes -= content.bytesize
            next unless row[:role] == :user
            break unless previous[index]&.dig(:input_digest) == @store.digest(parts: [project, content])

            index += 1
            start = rows.size - offset - 1
          end
          rows.drop(start)
        end

        def interpretation_skip_reason(content:, limit:, identity:, conversation:, exchange:, params:, **)
          return :invalid_input unless content.is_a?(String)
          return :invalid_encoding unless content.valid_encoding?
          return :input_budget if content.bytesize > limit
          return :duplicate if @store.observed?(identity: identity, event: ['input', conversation, exchange],
                                                replay_key: params[:event_key])

          prior = legacy_input(identity: identity, conversation: conversation, project: params[:project],
                               submitted: params[:submitted_exchange_id])
          prior&.fetch(:reason)
        end

        def linked_question(identity:, profile:, thread:, conversation:, state:, params:, **)
          question = profile.partnership.clarification_context(conversation: thread, reply: params[:in_reply_to])
          return unless question

          linked = Legion::Gaia::ResponseAttribution.question_delivered?(
            identity: identity, response_id: params[:in_reply_to], context_key: profile.context[:key],
            dialogue_scope: state[:history_epoch] || state[:generation], conversation_id: conversation,
            advisory_id: params[:advisory_id], exchange_id: params[:response_exchange_id], fact_id: question[:fact_id]
          )
          question if linked
        end
      end
    end
  end
end
