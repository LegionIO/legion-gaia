# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/agentic/language/partner_insights'
require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Gaia
    module ResponseAttribution
      # Only a confirmed delivery can support a natural-language rating.
      # An exact copy of the assistant's words cannot grade its own work.
      module Artifacts
        include Legion::Logging::Helper

        def delivered_goals(identity:, conversation_id:, context_key:, dialogue_scope: nil, comment: nil, **links)
          return [] unless identifier(value: conversation_id)

          ids = with_pending_delivery(identity:, context_key:, conversation_id:, dialogue_scope:, **links) do |receipt|
            next if comment && !independent_comment?(receipt:, comment:)

            artifact_ids(receipt:, context_key:)
          end
          Array(ids)
        end

        # The first stored span covers the entire delivered reply. Compare
        # presentation variants only after that exact, scoped proof matches.
        # The supplied text is never returned or passed to interpretation.
        def replayed_echo?(identity:, conversation_id:, context_key:, dialogue_scope:, response_id:, reply:, limit:,
                           comment:, **)
          return false unless reply.is_a?(String) && reply.valid_encoding? && reply.bytesize.between?(1, limit)
          return false unless [Encoding::UTF_8, Encoding::US_ASCII].include?(reply.encoding)

          spans_limit = Legion::Settings[:gaia][:learning][:attribution][:max_artifact_spans]
          with_pending_delivery(identity:, conversation_id:, context_key:, dialogue_scope:, response_id:) do |receipt|
            spans = receipt[:assistant_spans]
            next false unless spans.is_a?(Array) && spans.size.between?(1, spans_limit)
            next false unless spans.all? { |value| value.is_a?(String) && Journal::DIGEST.match?(value) }
            next false unless spans.first == span_digest(receipt:, text: reply.strip)

            Legion::Extensions::Agentic::Language::PartnerInsights::Grounding.echo_match?(text: reply, comment:)
          end == true
        end

        private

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

          receipts[id] = receipt.merge(assistant_spans: spans.freeze).freeze
          delivery
        end

        def assistant_spans(receipt:, text:, limit:, bytes:)
          return [] unless text.is_a?(String) && text.bytesize.between?(1, bytes)

          spans = {}
          source = Legion::Extensions::Agentic::Language::PartnerInsights::Grounding
          source.each_assistant_span(text:) do |part|
            comparable = source.echo_text(text: part)
            next unless comparable

            spans[span_digest(receipt:, text: comparable)] = true
            return [] if spans.size > limit
          end
          spans.keys
        end

        # Legacy callers can still report applied IDs. A present but empty
        # proof indicates an incomplete comparison, so no vote is admitted.
        def independent_comment?(receipt:, comment:)
          return true unless receipt.key?(:assistant_spans)

          spans = receipt[:assistant_spans]
          limit = Legion::Settings[:gaia][:learning][:attribution][:max_artifact_spans]
          return false unless spans.is_a?(Array) && spans.size.between?(1, limit)
          return false unless spans.all? { |value| value.is_a?(String) && Journal::DIGEST.match?(value) }

          comparable = Legion::Extensions::Agentic::Language::PartnerInsights::Grounding.echo_text(text: comment)
          return false unless comparable

          [comparable, comment.strip].uniq.none? { |text| spans.include?(span_digest(receipt:, text:)) }
        end

        def span_digest(receipt:, text:)
          scope = receipt.values_at(:identity, :dialogue_scope, :context_key, :conversation_id, :exchange_id,
                                    :advisory_id, :response_id)
          Digest::SHA256.hexdigest(Legion::JSON.dump([Legion::Gaia.agent_id, *scope, text]))
        end
      end
    end
  end
end
