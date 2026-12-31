# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/gaia/key_encoding'
require 'legion/logging/helper'

module Legion
  module Gaia
    module ResponseAttribution
      # Reuse only the profile actually applied to a matching delivered turn.
      module Profiles
        include Legion::Logging::Helper

        # Reuse only the profile on an exact retry of a delivered exchange.
        # The proof binds its current bytes and owner. It is never registered
        # as a fresh proposal and cannot be acknowledged as a second answer.
        def delivered_profile(identity:, conversation_id:, exchange_id:, context_key:, dialogue_scope:, prompt:, **)
          return unless prompt

          scope = { identity:, conversation_id:, exchange_id:, context_key:, dialogue_scope: }
          receipt = profile_receipt(scope:)
          return unless receipt

          fields = ['delivered_profile', Legion::Gaia.agent_id, scope, receipt[:advisory_id], prompt]
          Legion::Gaia::KeyEncoding.digest(parts: fields)
        end

        # A repeated setting gets a new evidence ID. After a restart the
        # receipt proves which of this input's settings were already standing.
        def delivered_preferences(identity:, conversation_id:, exchange_id:, context_key:, dialogue_scope:, **)
          receipt = profile_receipt(scope: { identity:, conversation_id:, exchange_id:, context_key:, dialogue_scope: })
          Array(receipt&.dig(:selected, :sources)).grep(Hash).filter_map do |source|
            next unless source[:field].to_s == 'system_prompt' && source[:type].to_s == 'preference'

            source.values_at(:domain, :source_id)
          end
        end

        private

        def profile_receipt(scope:)
          return unless scope.values.all? { |value| Legion::Gaia::Mind::Store.valid_id?(value: value) }

          with_pending_delivery(**scope) do |receipt|
            next if receipt[:teams_confirmation]
            next unless Legion::Gaia::ResponseAttribution::DELIVERED_OUTCOMES.include?(receipt[:delivery_status])
            next unless receipt.slice(*scope.keys) == scope && receipt[:response_id]

            applied = Array(receipt.dig(:selected, :adjustments)).any? do |item|
              item[:field].to_s == 'system_prompt' && item[:lifetime].to_s == 'profile' &&
                receipt[:adjustment_ids].include?(item[:adjustment_id])
            end
            receipt if applied
          end
        end
      end
    end
  end
end
