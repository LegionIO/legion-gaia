# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/agentic/language/partner_insights'
require 'legion/gaia/response_attribution/journal'
require 'legion/json'
require 'legion/gaia/key_encoding'
require 'legion/logging/helper'

module Legion
  module Gaia
    module ResponseAttribution
      # Only a confirmed delivery can support a natural-language rating.
      # An exact copy of the assistant's words cannot grade its own work.
      module Artifacts
        include Legion::Logging::Helper

        ASSISTANT_SPAN_FORMAT = 1

        def delivered_goals(identity:, conversation_id:, context_key:, dialogue_scope:, comment: nil,
                            require_spans: false, **links)
          return [] unless identifier(value: conversation_id)

          ids = with_pending_delivery(identity:, context_key:, conversation_id:, dialogue_scope:, **links) do |receipt|
            next if require_spans && !current_spans?(receipt:)
            next if comment && !independent_comment?(receipt:, comment:)

            artifact_ids(receipt:, context_key:)
          end
          Array(ids)
        end

        def replayed_echo?(identity:, conversation_id:, context_key:, dialogue_scope:, response_id:, reply:, limit:,
                           comment:, **)
          replay_comparison(identity:, conversation_id:, context_key:, dialogue_scope:, response_id:, reply:, limit:,
                            comment:) == true
        end

        # Only unversioned pending deliveries can need the host's existing
        # prompt and reply pair after the GAIA turn cache has been cleared.
        def needs_rendered_pair?(identity:, conversation_id:, context_key:, dialogue_scope:, response_id:, **)
          with_pending_delivery(identity:, conversation_id:, context_key:, dialogue_scope:, response_id:) do |receipt|
            !receipt.key?(:assistant_span_format)
          end == true
        end

        # A failed lookup supplies no judgment. A verified nonmatch can
        # proceed to ordinary review but never authorizes a grade on its own.
        def replay_comparison(identity:, conversation_id:, context_key:, dialogue_scope:, response_id:, reply:, limit:,
                              comment:, **)
          return unless reply.is_a?(String) && reply.valid_encoding? && reply.bytesize.between?(1, limit)
          return unless [Encoding::UTF_8, Encoding::US_ASCII].include?(reply.encoding)

          spans_limit = Legion::Settings[:gaia][:learning][:attribution][:max_artifact_spans]
          with_pending_delivery(identity:, conversation_id:, context_key:, dialogue_scope:, response_id:) do |receipt|
            spans = receipt[:assistant_spans]
            next unless comparable_spans?(receipt:, limit: spans_limit)

            # Older writers stored either exact or normalized fingerprints.
            # In the latter case require the whole reply and every original
            # span in order. The current reader may identify additional spans.
            matched = Legion::Gaia::KeyEncoding::FORMATS.any? do |format|
              next true if spans.first == span_digest(receipt: receipt, text: reply.strip, format: format)

              observed = assistant_spans(receipt: receipt, text: reply, limit: spans_limit, bytes: limit,
                                         format: format)
              observed.first == spans.first && observed.intersection(spans) == spans
            end
            next unless matched

            Legion::Extensions::Agentic::Language::PartnerInsights::Grounding.echo_match?(text: reply, comment:)
          end
        end

        private

        def current_spans?(receipt:)
          receipt.key?(:assistant_span_format) && comparable_spans?(receipt:)
        end

        def comparable_spans?(receipt:, limit: Legion::Settings[:gaia][:learning][:attribution][:max_artifact_spans])
          if receipt.key?(:assistant_span_format) && !receipt[:assistant_span_format].eql?(ASSISTANT_SPAN_FORMAT)
            return false
          end

          spans = receipt[:assistant_spans]
          return false unless spans.is_a?(Array) && spans.size.between?(1, limit)

          spans.all? { |value| value.is_a?(String) && Legion::Gaia::ResponseAttribution::Journal::DIGEST.match?(value) }
        end

        def artifact_ids(receipt:, context_key:)
          Array(receipt.dig(:selected, :adjustments)).filter_map do |entry|
            next unless entry[:kind] == 'artifact' && entry[:scope] == context_key

            entry[:goal_id] if Array(receipt[:adjustment_ids]).include?(entry[:adjustment_id])
          end.uniq
        end

        # The renderer runs once, outside the journal update and only after
        # receipt validation. No answer text is retained or sent to a model.
        def stage_delivery(request:, state:, **)
          delivery = prepare_receipt(**request, state:)
          return delivery unless delivery[:recorded] && block_given?

          receipts = delivery.fetch(:state).fetch(:receipts)
          id = request.fetch(:advisory_id)
          receipt = receipts.fetch(id)

          limit = request.fetch(:policy).fetch(:max_artifact_spans)
          language = Legion::Settings[:extensions][:agentic][:language][:partner]
          bytes = language[:max_recent_bytes]
          enabled = limit.positive? && bytes.positive? && language[:max_recent_messages].positive?
          spans = enabled ? assistant_spans(receipt:, text: yield, limit:, bytes:) : []
          return delivery if spans.empty? && artifact_ids(receipt:, context_key: receipt[:context_key]).empty?

          receipts[id] =
            receipt.merge(assistant_spans: spans.freeze, assistant_span_format: ASSISTANT_SPAN_FORMAT).freeze
          delivery
        end

        def assistant_spans(receipt:, text:, limit:, bytes:, format: :compact)
          return [] unless text.is_a?(String) && text.bytesize.between?(1, bytes)

          spans = {}
          source = Legion::Extensions::Agentic::Language::PartnerInsights::Grounding
          source.each_assistant_span(text:) do |part|
            comparable = source.echo_text(text: part)
            next unless comparable

            spans[span_digest(receipt: receipt, text: comparable, format: format)] = true
            return [] if spans.size > limit
          end
          spans.keys
        end

        # Legacy callers can still report applied IDs. A present but empty
        # proof indicates an incomplete comparison, so no vote is admitted.
        def independent_comment?(receipt:, comment:)
          return true unless receipt.key?(:assistant_spans) || receipt.key?(:assistant_span_format)
          return false unless comparable_spans?(receipt:)

          spans = receipt[:assistant_spans]

          comparable = Legion::Extensions::Agentic::Language::PartnerInsights::Grounding.echo_text(text: comment)
          return false unless comparable

          [comparable, comment.strip].uniq.none? do |text|
            Legion::Gaia::KeyEncoding::FORMATS.any? { |format| spans.include?(span_digest(receipt: receipt, text: text, format: format)) }
          end
        end

        def span_digest(receipt:, text:, format: :compact)
          scope = receipt.values_at(:identity, :dialogue_scope, :context_key, :conversation_id, :exchange_id,
                                    :advisory_id, :response_id)
          Legion::Gaia::KeyEncoding.digest(parts: [Legion::Gaia.agent_id, *scope, text], format: format)
        end
      end
    end
  end
end
