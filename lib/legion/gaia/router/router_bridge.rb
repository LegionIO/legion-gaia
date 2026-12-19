# frozen_string_literal: true

require 'securerandom'
require 'legion/gaia/input_frame'
require 'legion/gaia/output_frame'
require 'legion/gaia/router/bridge'
require 'legion/gaia/router/worker_routing'

module Legion
  module Gaia
    module Router
      class RouterBridge < Legion::Gaia::Router::Bridge
        include Legion::Logging::Helper

        attr_reader :worker_routing, :channel_registry

        DESTINATION_FIELDS = %i[conversation_id tenant_id team_id user_id slack_channel slack_thread_ts].freeze
        AUTH_FIELDS = %i[principal_id aad_object_id user_id tenant_id team_id channel_identity].freeze

        def initialize(channel_registry:, worker_routing: nil, allowed_worker_ids: [], managed: false, **)
          super(managed: managed)
          @channel_registry = channel_registry
          @worker_routing = worker_routing || Legion::Gaia::Router::WorkerRouting.new(
            allowed_worker_ids: allowed_worker_ids
          )
        end

        def stop(**)
          Legion::Gaia::TrackerPersistence.write_lock.synchronize do
            @worker_routing.clear!
            super
          end
        end

        def route_inbound(input_frame:, **)
          session, payload = Legion::Gaia::TrackerPersistence.write_lock.synchronize do
            return { success: false, routed: false, reason: :not_started } unless current_session?(session: @session)
            return { success: false, routed: false, reason: :invalid_frame } unless valid_input?(input_frame)

            identity = authorized_identity(frame: input_frame)
            return { success: false, routed: false, reason: :unauthorized_identity } unless identity

            tenant = input_frame.auth_context[:tenant_id] || input_frame.auth_context[:team_id]
            route = @worker_routing.resolve(identity: identity, tenant_id: tenant, discover: true)
            unless route
              return { success: false, routed: false, queued: false,
                       reason: :worker_not_found, frame_id: input_frame.id }
            end

            [@session, reserve_input(input_frame, identity, route)]
          end

          # A local Mesh delivery may run the recipient on this thread.
          # Release the shared state lock before invoking the handoff.
          publish_input(session, payload)
        end

        # Only the active Mesh attachment can return a reply. Recheck the
        # binding and use the destination captured by this router at ingress.
        def route_outbound(payload:, session: nil, **)
          Legion::Gaia::TrackerPersistence.write_lock.synchronize do
            return rejected(:not_started) unless started?
            return rejected(:stale_session) unless current_session?(session: session)
            return rejected(:invalid_frame) unless valid_payload?(role: :router, payload: payload)

            token = payload[:route_token]
            route = @pending[token]
            return rejected(:unmatched_reply) unless route && authorized_reply?(route, payload)

            frame = output_frame(payload, route)
            return rejected(:invalid_frame) unless frame

            delivery = @channel_registry.deliver(output_frame: frame)
            delivered = delivery[:delivered] == true && !delivery[:error] && delivery[:success] != false
            @pending.delete(token) if delivered
            delivery.merge(success: delivered, delivered: delivered, frame_id: frame.id)
          end
        end

        private

        def attach
          Legion::Extensions::Mesh::Helpers::GaiaRouter.attach(
            role: :router, receiver: self, allowed_worker_ids: @worker_routing.allowed_worker_ids
          )
        end

        def valid_input?(frame)
          return false unless frame.is_a?(Legion::Gaia::InputFrame) && frame.content
          return false unless frame.auth_context.is_a?(Hash) && frame.metadata.is_a?(Hash)
          return false unless frame.received_at.is_a?(Time) && label?(frame.channel_id)
          return false unless Legion::Gaia::Mind::Store.valid_id?(value: frame.id)
          return false if frame.channel_id.to_s == 'slack' && frame.metadata[:slack_channel].to_s.empty?

          %i[tenant_id team_id].all? do |key|
            !frame.auth_context[key] || !frame.metadata[key] || frame.metadata[key] == frame.auth_context[key]
          end
        end

        def reserve_input(frame, identity, binding)
          worker_id = binding[:worker_id]
          token = SecureRandom.hex(32)
          destination = frame.metadata.slice(*DESTINATION_FIELDS).merge(frame.auth_context.slice(:tenant_id, :team_id))
          route = { binding: binding, identity: identity, id: frame.id.dup.freeze, channel_id: frame.channel_id.to_sym,
                    session_id: frame.session_continuity_id&.dup&.freeze,
                    destination: destination.transform_values { |value| value.dup.freeze } }
          payload = frame.to_h.merge(
            auth_context: frame.auth_context.slice(*AUTH_FIELDS), received_at: frame.received_at.iso8601(9),
            worker_id: worker_id, route_token: token, routed_at: Time.now.utc.iso8601(9)
          )
          remember(key: token, route: route)
          payload
        end

        def publish_input(session, payload)
          result = session.publish_input(frame: payload, worker_id: payload[:worker_id])
          success = result[:success] == true
          { success: success, routed: success, worker_id: payload[:worker_id], frame_id: payload[:id],
            reason: result[:reason] }.compact
        ensure
          unless success
            Legion::Gaia::TrackerPersistence.write_lock.synchronize do
              @pending.delete(payload[:route_token]) if session.equal?(@session)
            end
          end
        end

        def authorized_reply?(route, payload)
          identity = route[:identity]
          return false unless payload[:in_reply_to] == route[:id] && payload[:channel_id].to_sym == route[:channel_id]
          return false unless payload[:session_continuity_id] == route[:session_id]
          return false unless route[:binding][:worker_id] == payload[:worker_id]

          binding = @worker_routing.resolve(identity: identity, tenant_id: route[:binding][:tenant_id])
          return false unless binding.equal?(route[:binding])
          return false if Legion::Gaia::BondRegistry.blocked?(identity: identity)

          metadata = payload[:metadata] || {}
          return false if metadata[:proactive] || metadata[:target_user] || metadata[:identity] != identity

          metadata.slice(*DESTINATION_FIELDS).all? { |key, value| route[:destination][key] == value }
        end

        def output_frame(payload, route)
          created_at = payload[:created_at] ? frame_time(payload[:created_at]) : Time.now.utc
          return unless created_at
          return unless payload[:channel_hints].nil? || payload[:channel_hints].is_a?(Hash)

          Legion::Gaia::OutputFrame.new(
            id: payload[:id], content: payload[:content], content_type: payload[:content_type]&.to_sym || :text,
            channel_id: route[:channel_id], in_reply_to: route[:id], session_continuity_id: route[:session_id],
            channel_hints: payload[:channel_hints] || {}, created_at: created_at,
            metadata: route[:destination].merge(identity: route[:identity])
          )
        end

        def rejected(reason)
          { success: false, delivered: false, reason: reason }
        end
      end
    end
  end
end
