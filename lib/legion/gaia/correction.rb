# frozen_string_literal: true

require 'legion/extensions/agentic/defense/epistemic_vigilance'
require 'legion/extensions/agentic/language/partner_signals'
require 'legion/gaia/settings'
require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Gaia
    # Only corrections to presentation are data. Identity, approval, source
    # IDs and the human's reaction belong to the verified delivery record.
    module Correction
      extend Legion::Logging::Helper

      LABEL = /\A[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}\z/
      LABEL_FIELDS = %i[format rejected_format tone verbosity technical_depth].freeze
      TOKEN_FIELDS = %i[budget_tokens max_tokens].freeze

      module_function

      def label(value:, **)
        return unless value.is_a?(String) && value.ascii_only? && LABEL.match?(value)

        value.dup if Legion::Extensions::Agentic::Defense::EpistemicVigilance.safe_label?(text: value, max_bytes: 128)
      end

      def constraint(value:, stored: false, **)
        return unless value.is_a?(String) || value.is_a?(Hash)

        limit = Legion::Gaia::Settings::CORRECTION_BYTES_LIMIT
        unless stored
          policy = Legion::Settings[:gaia][:learning][:attribution]
          Legion::Gaia::Settings.validate_attribution!(policy: policy)
          limit = policy.fetch(:max_correction_bytes)
        end
        return text(value: value, limit: limit) if value.is_a?(String)

        result = value.slice(*LABEL_FIELDS).transform_values { |item| label(value: item) }.compact
        result.merge!(token_limits(value: value))
        flags = value[:rejected_content_flags]
        if flags.is_a?(Array) && flags.size.between?(1, limit) && flags.all? { |flag| label(value: flag) }
          result[:rejected_content_flags] = flags.map(&:dup).uniq
        end
        result unless result.empty? || Legion::JSON.dump(result).bytesize > limit
      end

      def token_limits(value:)
        return {} unless value.values_at(:unit, :units).compact.all? { |unit| unit == 'tokens' }

        value.slice(*TOKEN_FIELDS).select { |_, n| n.is_a?(Integer) && n.positive? && n.bit_length <= 63 }
      end
      private_class_method :token_limits

      def screened(payload:, stored: false, **)
        return payload unless payload.is_a?(Hash) && payload.key?(:corrected_constraint)

        copy = payload.merge(corrected_constraint: constraint(value: payload[:corrected_constraint], stored: stored))
        copy[:domain] = label(value: payload[:domain]) if payload.key?(:domain)
        copy
      end

      # A named task narrows a correction. A presentation dimension such
      # as length or tone can still apply across tasks in the same scope.
      def applies_to_task?(trace:, payload:, task:, **)
        return true unless payload.is_a?(Hash)
        return true unless trace[:trace_type].to_s == 'correction' || Array(trace[:domain_tags]).include?('correction')

        domain = payload[:domain].to_s
        !Legion::Extensions::Agentic::Language::PartnerSignals::TOPICS.key?(domain) || domain == task.to_s
      end

      def trace_content(payload:, correction:, **)
        if correction
          return unless payload.is_a?(Hash)

          return constraint(value: payload[:corrected_constraint], stored: true)
        end

        payload unless payload.is_a?(Hash) && payload.key?(:corrected_constraint)
      end

      # The same Defense boundary used by conversational learning delegates
      # to Privatecore and honors the current deployment's tighter limits.
      def text(value:, limit:)
        return if value.bytesize > limit

        defense = Legion::Extensions::Agentic::Defense::EpistemicVigilance
        return unless defense.eligible_text?(text: value, max_bytes: limit)
        return unless defense.safe_label?(text: value, max_bytes: limit)

        value.dup if defense.eligible_result?(text: value, max_bytes: limit)
      end
      private_class_method :text
    end
  end
end
