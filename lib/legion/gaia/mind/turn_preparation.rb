# frozen_string_literal: true

require 'legion/extensions/agentic/language/partner_insights'
require 'legion/extensions/agentic/language/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      module TurnPreparation
        include Legion::Logging::Helper

        def prepare_turn(frame:, identity:, conversation:, exchange:, previous_response: nil, **)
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
                          profile: profile, previous_response: previous_response)
        end

        private

        def build_turn_view(frame:, identity:, state:, conversation:, profile:, previous_response:, **)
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
          reader = Legion::Extensions::Agentic::Language::PartnerInsights.new(
            content: frame.content, prior: prior, domain: params[:domain], content_type: frame.content_type,
            previous_response: params[:in_reply_to] && previous_response, source_type: :human_direct,
            project_context: !params[:project].nil?, clarification: clarification
          )
          # A linked correction or withdrawal must be resolved before offering
          # the affected context in this reply.
          { reader: reader, revision: partner.revision, conversation: thread, immediate: !prior.empty? }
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
