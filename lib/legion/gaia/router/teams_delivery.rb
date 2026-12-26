# frozen_string_literal: true

require 'digest/sha2'
require 'legion/gaia/channels/teams_adapter'
require 'legion/gaia/mind/store'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/settings'

module Legion
  module Gaia
    module Router
      # The router keeps the live Teams destination only on this attachment.
      # A receipt can identify a completed send, never authorize another one.
      class TeamsDelivery
        include Legion::Logging::Helper

        attr_reader :expires_at

        class << self
          include Legion::Logging::Helper

          def capture(adapter:, frame:, **)
            return unless adapter.is_a?(Legion::Gaia::Channels::TeamsAdapter) && frame.human_direct?

            ref = adapter.conversation_store.conversation(
              tenant_id: frame.auth_context[:tenant_id], conversation_id: frame.metadata[:conversation_id]
            )
            return unless ref&.conversation_type == 'personal'

            new(adapter: adapter, reference: ref)
          end

          # Both parties calculate this from their own copy of the accepted
          # route. The token and the response text stay out of the journal.
          def binding_for(route:, frame:, worker_id:, token:, expires_at:, **)
            fields = [worker_id, token, route[:identity], route[:tenant_id], route[:conversation_id],
                      route[:exchange_id], route[:session_id], frame.channel_id.to_s, frame.in_reply_to,
                      frame.id, frame.content_type.to_s, frame.content, expires_at]
            Digest::SHA256.hexdigest(Legion::JSON.dump(fields))
          end
        end

        def initialize(adapter:, reference:, **)
          @adapter = adapter
          @reference = reference
          @expires_at = Time.now.to_i + Legion::Settings[:gaia][:session][:ttl]
        end

        def matches?(frame:, **)
          ids = [@reference.user_id, @reference.tenant_id, @reference.conversation_id, @reference.last_activity_id]
          return false unless @adapter.started? && ids.all? { |id| Legion::Gaia::Mind::Store.valid_id?(value: id) }

          @reference.user_id == frame.auth_context[:user_id] &&
            @reference.tenant_id == frame.auth_context[:tenant_id] &&
            @reference.conversation_id == frame.metadata[:conversation_id] &&
            @reference.last_activity_id == frame.metadata[:exchange_id]
        end

        def current?(registry:, **)
          return false if Time.now.to_i >= @expires_at || !@adapter.started?
          return false unless registry.adapter_for(:teams).equal?(@adapter)

          current = @adapter.conversation_store.conversation(
            tenant_id: @reference.tenant_id, conversation_id: @reference.conversation_id
          )
          @adapter.same_destination?(reference: @reference, current: current)
        end

        def match_reply?(route:, frame:, token:, requested:, **)
          return false unless requested.is_a?(String)
          return false if route[:confirmation] && route[:confirmation][:binding] != requested

          requested == self.class.binding_for(
            route: route, frame: frame, worker_id: route[:binding][:worker_id], token: token, expires_at: @expires_at
          )
        end

        def deliver(registry:, frame:, route:, requested:, **)
          result = registry.deliver(output_frame: frame, expected_adapter: @adapter, expected_reference: @reference)
          return unless result[:delivered] && result[:response_id] && result[:response_id] != route[:exchange_id]

          { kind: 'teams_delivery_v1', id: frame.id, worker_id: route[:binding][:worker_id],
            in_reply_to: route[:id], binding: requested, response_id: result[:response_id],
            expires_at: @expires_at }.freeze
        end
      end
    end
  end
end
