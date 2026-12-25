# frozen_string_literal: true

require 'legion/extensions/agentic/language/partner_insights'
require 'legion/extensions/agentic/language/settings'
require 'legion/gaia/mind/deferred_condition'
require 'legion/gaia/mind/turn_learning'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      module TurnPreparation
        include Legion::Logging::Helper

        def self.host_context(metadata:, channel_id:, previous_response:, **)
          context = metadata.slice(:advisory_id, :response_exchange_id, :domain, :corrected_constraint, :event_key)
          cold = block_given? && metadata[:cold_human] == true && channel_id.to_s == 'api' && previous_response.nil?
          context[:cold_human] = true if cold
          context
        end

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
          content = frame.content
          partner = profile.partnership
          thread = partner.thread(conversation_id: conversation)
          clarification = linked_question(identity:, profile:, thread:, conversation:, state:, params:)
          prior = [clarification.delete(:prior)] if clarification
          prior ||= partner.prior(conversation: thread, content:)
          recent, copied, anchor = review_dialogue(frame:, identity:, state:, thread:, language:, partner:,
                                                   clarification:, &)
          match = Legion::Gaia::Mind::DeferredCondition.restatement(frame:, prior:, profile:, language:, state:,
                                                                    store: @store, &method(:human_proof))
          reader = Legion::Extensions::Agentic::Language::PartnerInsights.new(
            content:, prior:, recent_turns: recent || [], domain: params[:domain], content_type: frame.content_type,
            previous_response: params[:in_reply_to] && previous_response, source_type: :human_direct,
            project_context: !params[:project].nil?, clarification:, quoted_checklists: true, statement_match: match
          )
          immediate = immediate_interpretation?(reader:, params:, previous_response:, recent:, identity:, profile:,
                                                state:)
          view = { reader:, revision: partner.revision(conversation: thread), conversation: thread, immediate:, match: }
          if Legion::Gaia::Mind::TurnLearning.queueable?(frame:, immediate:)
            view[:question_need] = partner.question_need(frame:, prior:, anchor:)
          end
          view[:dialogue_anchor] = anchor if recent&.any?
          view[:assistant_echo] =
            copied.nil? ? reply_echo(params:, recent:, previous_response:, comment: content) : copied
          view[:work_revision] = prior.last[:work_revision] if prior.last&.key?(:work_revision)
          view
        end

        # Compare only a linked, verified answer. Nothing from that reply
        # enters the contact record or the calibration journal.
        def reply_echo(params:, recent:, previous_response:, comment:, **)
          return unless params[:in_reply_to]

          last = recent&.last
          reply = last&.dig(:role) == :assistant ? last[:content] : previous_response
          return unless reply.is_a?(String) && !reply.strip.empty?

          Legion::Extensions::Agentic::Language::PartnerInsights::Grounding.echo_match?(text: reply, comment:)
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
        def recent_dialogue(state:, thread:, params:, limits:, anchor:, **, &)
          count, bytes = limits.values_at(:max_recent_messages, :max_recent_bytes)
          if anchor && count.positive? && bytes.positive?
            previous = admitted_inputs(state:, thread:, count:)
            if previous.empty? && params[:cold_human] == true
              return resume_human(state:, thread:, params:, anchor:, bytes:, &)
            end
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

        # Bind the latest admitted API input to the existing conversation
        # marker. A correction or replacement invalidates this proof.
        def remember_human!(profile:, state:, turn:, metadata:, retry_digest:, interpretation:, receipt:, token:, **)
          return unless retry_digest && metadata[:cold_human] == true && metadata[:channel_id].to_s == 'api'
          return unless %i[interpreted queued partial].include?(interpretation&.dig(:status))
          return if turn[:withdrawal] || turn[:reaction] || turn[:clarification]

          if receipt[:history_changed]
            return remember_amendment!(state:, profile:, token:, interpretation:, digest: retry_digest)
          end

          limits = Legion::Settings[:extensions][:agentic][:language][:partner]
          return unless limits[:max_recent_messages].positive? && limits[:max_recent_bytes].positive?

          bind_input!(state:, profile:, token:, digest: retry_digest)
        end

        def human_proof(state:, thread:, anchor:, digest:, **)
          @store.digest(parts: ['admitted_human', state[:owner], state[:generation], thread,
                                *anchor.values_at(:scope, :input_id, :work_epoch, :epoch), digest])
        end

        # A client-supplied assistant message is never vouched for by an
        # admitted human input. A resumed conversation may supply one human only.
        def resume_human(state:, thread:, params:, anchor:, bytes:, **)
          context = state[:contexts].find { |row| row[:key] == anchor[:scope] }
          prior = context[:last_inputs].find { |row| row[:conversation] == thread && row[:id] == anchor[:input_id] }
          return [] unless prior && prior[:human_proof]

          offered = yield(cold_human: true, max_messages: 1, max_bytes: bytes)
          text = proposed_human(rows: offered, bytes:)
          if text
            digest = @store.digest(parts: [params[:project], text])
            matched = prior[:human_proof] == human_proof(state:, thread:, anchor:, digest:)
          end
          log.debug(conv_id: params[:conversation_id], exchange_id: params[:exchange_id]) do
            "[gaia] action=dialogue_context source=verified_human_only matched=#{matched ? 1 : 0}"
          end
          matched ? [{ role: :user, content: text }] : []
        end

        def proposed_human(rows:, bytes:, **)
          return unless rows.is_a?(Array) && rows.size == 1

          row = rows.first
          return unless row.is_a?(Hash) && row.size == 2 && row[:role] == :user

          text = row[:content]
          return unless text.is_a?(String) && text.bytesize.between?(1, bytes) && text.valid_encoding?
          return unless [Encoding::US_ASCII, Encoding::UTF_8].include?(text.encoding)

          text.dup.freeze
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
