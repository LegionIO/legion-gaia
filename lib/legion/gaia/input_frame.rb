# frozen_string_literal: true

require 'securerandom'
require 'legion/apollo/helpers/gaia_state'
require 'legion/gaia/correction'
require 'legion/logging/helper'

module Legion
  module Gaia
    include Legion::Logging::Helper

    InputFrame = ::Data.define(
      :id,
      :content,
      :content_type,
      :channel_id,
      :channel_capabilities,
      :device_context,
      :session_continuity_id,
      :auth_context,
      :metadata,
      :received_at,
      :principal_id
    ) do
      include Legion::Logging::Helper

      def initialize( # rubocop:disable Metrics/ParameterLists
        content:,
        channel_id:,
        id: SecureRandom.uuid,
        content_type: :text,
        channel_capabilities: [],
        device_context: {},
        session_continuity_id: nil,
        auth_context: {},
        metadata: {},
        received_at: Time.now.utc,
        principal_id: nil
      )
        metadata = Legion::Gaia::Correction.screened(payload: metadata)
        super
      end

      def text?
        [:text, 'text'].include?(content_type)
      end

      def human_direct?
        [:human_direct, 'human_direct'].include?(metadata[:source_type])
      end

      def salience
        metadata[:salience] || 0.0
      end

      def resolved_principal_id
        principal_id || auth_context&.dig(:principal_id)
      end

      # Native channel adapters bind their user to a tenant or workspace.
      # Elsewhere a display identity alone cannot identify the speaker.
      def bound_human?(identity:, **)
        return false unless identity && (resolved_principal_id || %w[teams slack].include?(channel_id.to_s))

        kind = auth_context&.dig(:type) || auth_context&.dig(:principal_type)
        kind.nil? || kind.to_s == 'human'
      end

      def authenticated_identity(**)
        context = auth_context || {}
        native = %w[teams slack].include?(channel_id.to_s)
        explicit = resolved_principal_id || (context[:identity] unless native)
        return explicit unless explicit.to_s.strip.empty?

        case channel_id.to_s
        when 'teams'
          user = context[:aad_object_id] || context[:user_id]
          scope = context[:tenant_id]
        when 'slack'
          user = context[:user_id]
          scope = context[:team_id]
        end
        return nil if user.to_s.empty? || scope.to_s.empty?

        "#{channel_id}:#{scope}:#{user}"
      end

      def to_signal(**)
        identity = authenticated_identity
        prediction = metadata[:prediction_request]
        signal_metadata = if prediction.is_a?(Hash) && identity
                            { prediction_request: prediction.slice(:domain, :description, :expected_outcome) }
                          else
                            {}
                          end
        {
          value: content,
          source_type: human_direct? ? :human_direct : metadata[:source_type] || :ambient,
          private: private_input?,
          salience: salience,
          channel_id: channel_id,
          frame_id: id,
          received_at: received_at,
          principal_id: resolved_principal_id,
          identity: identity,
          conversation_id: metadata[:conversation_id],
          exchange_id: metadata[:exchange_id],
          session_continuity_id: session_continuity_id,
          metadata: signal_metadata
        }
      end

      private

      def private_input?
        metadata[:private] == true || metadata[:incognito] == true ||
          %w[team private local].include?(metadata[:access_scope].to_s.downcase) ||
          Legion::Apollo::Helpers::GaiaState.restricted?(payload: metadata)
      end
    end
  end
end
