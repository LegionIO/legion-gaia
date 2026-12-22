# frozen_string_literal: true

require 'legion/extensions/agentic/defense/epistemic_vigilance'
require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Gaia
    # Only corrections to presentation are data. Identity, approval, source
    # IDs and the human's reaction belong to the verified delivery record.
    module Correction
      extend Legion::Logging::Helper

      MAX_BYTES = 2048
      LABEL = /\A[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}\z/
      LABEL_FIELDS = %i[format rejected_format tone verbosity technical_depth].freeze
      TOKEN_FIELDS = %i[budget_tokens max_tokens].freeze

      module_function

      def label(value:, **)
        return unless value.is_a?(String) && value.ascii_only? && LABEL.match?(value)

        value.dup if Legion::Extensions::Agentic::Defense::EpistemicVigilance.safe_label?(text: value, max_bytes: 128)
      end

      def constraint(value:, **)
        return text(value: value) if value.is_a?(String)
        return unless value.is_a?(Hash)

        result = value.slice(*LABEL_FIELDS).transform_values { |item| label(value: item) }.compact
        result.merge!(token_limits(value: value))
        flags = value[:rejected_content_flags]
        if flags.is_a?(Array) && flags.size.between?(1, MAX_BYTES) && flags.all? { |flag| label(value: flag) }
          result[:rejected_content_flags] = flags.map(&:dup).uniq
        end
        result unless result.empty? || Legion::JSON.dump(result).bytesize > MAX_BYTES
      end

      def token_limits(value:)
        return {} unless value.values_at(:unit, :units).compact.all? { |unit| unit == 'tokens' }

        value.slice(*TOKEN_FIELDS).select { |_, n| n.is_a?(Integer) && n.positive? && n.bit_length <= 63 }
      end
      private_class_method :token_limits

      def screened(payload:, **)
        return payload unless payload.is_a?(Hash) && payload.key?(:corrected_constraint)

        copy = payload.merge(corrected_constraint: constraint(value: payload[:corrected_constraint]))
        copy[:domain] = label(value: payload[:domain]) if payload.key?(:domain)
        copy
      end

      def trace_content(payload:, correction:, **)
        if correction
          return unless payload.is_a?(Hash)

          return constraint(value: payload[:corrected_constraint])
        end

        payload unless payload.is_a?(Hash) && payload.key?(:corrected_constraint)
      end

      # The same Defense boundary used by conversational learning delegates
      # to Privatecore and honors the current deployment's tighter limits.
      def text(value:)
        return if value.bytesize > MAX_BYTES

        defense = Legion::Extensions::Agentic::Defense::EpistemicVigilance
        return unless defense.eligible_text?(text: value, max_bytes: MAX_BYTES)
        return unless defense.safe_label?(text: value, max_bytes: MAX_BYTES)

        value.dup if defense.eligible_result?(text: value, max_bytes: MAX_BYTES)
      end
      private_class_method :text
    end
  end
end
