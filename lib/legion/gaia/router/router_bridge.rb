# frozen_string_literal: true

require 'securerandom'
require 'legion/gaia/input_frame'
require 'legion/gaia/output_frame'
require 'legion/gaia/router/bridge'
require 'legion/gaia/router/teams_delivery'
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
          super { @worker_routing.clear! }
        end

        def route_inbound(frame = nil, input_frame: frame, **)
          attachment = active_attachment
          return unrouted(:not_started) unless attachment
          return unrouted(:invalid_frame) unless valid_input?(input_frame)

          identity = authorized_identity(frame: input_frame)
          return unrouted(:unauthorized_identity) unless identity
          return unrouted(:stale_session) unless current_session?(session: attachment.session)

          context = { conv_id: input_frame.metadata[:conversation_id], exchange_id: input_frame.metadata[:exchange_id] }
          log.debug("Mesh route lookup frame=#{input_frame.id} channel=#{input_frame.channel_id}", **context)
          tenant = input_frame.auth_context[:tenant_id] || input_frame.auth_context[:team_id]
          route = @worker_routing.resolve(identity: identity, tenant_id: tenant, discover: true)
          return unrouted(:worker_not_found, **context).merge(queued: false, frame_id: input_frame.id) unless route

          if input_frame.channel_id.to_s == 'teams'
            teams = Legion::Gaia::Router::TeamsDelivery.capture(
              adapter: @channel_registry.adapter_for(:teams), frame: input_frame
            )
            return unrouted(:binding_changed, **context) if teams && !teams.matches?(frame: input_frame)
          end
          payload = reserve_input(attachment, input_frame, identity, route, teams: teams)
          return unrouted(:pending_full, **context) if payload == :full
          return unrouted(:duplicate, **context) unless payload

          publish_input(attachment, payload, identity, route)
        end

        # Only the active Mesh attachment can return a reply. Recheck the
        # binding and use the destination captured by this router at ingress.
        def route_outbound(message = nil, payload: message, session: nil, **)
          return rejected(:not_started) unless started?

          attachment = active_attachment(session)
          return rejected(:stale_session) unless attachment
          return rejected(:invalid_frame) unless valid_payload?(role: :router, payload: payload)

          token = payload[:route_token]
          route = attachment.pending[token]
          return rejected(:unmatched_reply) unless route.is_a?(Hash) && authorized_reply?(route, payload)

          frame = output_frame(payload, route)
          return rejected(:invalid_frame) unless frame

          requested = payload.dig(:metadata, :teams_delivery_v1)
          if requested || route[:confirmation]
            valid = route[:teams]&.match_reply?(route: route, frame: frame, token: token, requested: requested)
            return rejected(:unmatched_reply) unless valid
          end

          claim = Object.new
          return rejected(:unmatched_reply) unless attachment.pending.replace_pair(token, route, claim)

          deliver_reply(attachment, token, route, claim, frame, requested: requested)
        end

        private

        def attach
          Legion::Extensions::Mesh::Helpers::GaiaRouter.attach(
            role: :router, receiver: self, allowed_worker_ids: @worker_routing.allowed_worker_ids,
            delivery_receipts: true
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

        def destination_for(frame)
          destination = frame.metadata.slice(*DESTINATION_FIELDS).merge(frame.auth_context.slice(:tenant_id, :team_id))
          destination.transform_values { |value| value.dup.freeze }
        end

        def reserve_input(attachment, frame, identity, binding, teams:)
          worker_id = binding[:worker_id]
          token = SecureRandom.hex(32)
          route = { binding: binding, identity: identity, id: frame.id.dup.freeze, channel_id: frame.channel_id.to_sym,
                    exchange_id: frame.metadata[:exchange_id]&.dup&.freeze,
                    session_id: frame.session_continuity_id&.dup&.freeze,
                    destination: destination_for(frame) }
          metadata = frame.metadata.except(:teams_delivery_v1, 'teams_delivery_v1')
          if teams
            route.merge!(teams: teams, tenant_id: route[:destination][:tenant_id],
                         conversation_id: route[:destination][:conversation_id])
            metadata[:teams_delivery_v1] = teams.expires_at
          end
          payload = frame.to_h.merge(
            metadata: metadata,
            auth_context: frame.auth_context.slice(*AUTH_FIELDS), received_at: frame.received_at.iso8601(9),
            worker_id: worker_id, route_token: token, routed_at: Time.now.utc.iso8601(9)
          )
          saved = remember(pending: attachment.pending, key: token, route: route)
          saved.is_a?(Hash) ? payload : saved
        end

        def publish_input(attachment, payload, identity, binding)
          context = { conv_id: payload[:metadata][:conversation_id], exchange_id: payload[:metadata][:exchange_id] }
          return unrouted(:unauthorized_identity, **context) if Legion::Gaia::BondRegistry.blocked?(identity: identity)
          unless current_session?(session: attachment.session) &&
                 @worker_routing.current?(identity: identity, binding: binding)
            return unrouted(:stale_session, **context)
          end

          started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
          result = attachment.session.publish_input(frame: payload, worker_id: payload[:worker_id])
          success = result[:success] == true
          elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
          details = "frame=#{payload[:id]} worker=#{payload[:worker_id]} duration_ms=#{elapsed.round(3)}"
          if success
            log.info("Mesh input published #{details}", **context)
          else
            log.warn("Mesh input publication failed #{details} reason=#{result[:reason]}", **context)
          end
          { success: success, routed: success, worker_id: payload[:worker_id], frame_id: payload[:id],
            reason: result[:reason] }.compact
        ensure
          attachment.pending.delete(payload[:route_token]) unless success
        end

        def deliver_reply(attachment, token, route, claim, frame, requested:)
          identity = route[:identity]
          binding = route[:binding]
          context = { conv_id: route[:destination][:conversation_id], exchange_id: route[:exchange_id] }
          log.debug("Mesh reply claimed frame=#{frame.id} channel=#{frame.channel_id}", **context)
          return rejected(:unmatched_reply) if Legion::Gaia::BondRegistry.blocked?(identity: identity)
          return rejected(:stale_session) unless current_session?(session: attachment.session)
          return rejected(:unmatched_reply) unless @worker_routing.current?(identity: identity, binding: binding)

          if route[:teams]
            return rejected(:unmatched_reply) unless route[:teams].current?(registry: @channel_registry)

            # Once a personal send starts, even a timeout is ambiguous.
            attempted = true
            if requested
              return deliver_teams(attachment, route, frame, requested) do |receipt|
                attachment.pending.replace_pair(token, claim, route.merge(confirmation: receipt).freeze)
              end
            end
          end
          result = deliver_channel(frame, context)
        ensure
          if attempted || result&.fetch(:delivered)
            attachment.pending.delete_pair(token, claim)
          else
            attachment.pending.replace_pair(token, claim, route)
          end
        end

        def deliver_channel(frame, context)
          delivery = @channel_registry.deliver(output_frame: frame)
          delivered = delivery[:delivered] == true && !delivery[:error] && delivery[:success] != false
          if delivered
            log.info("Mesh reply delivered frame=#{frame.id} channel=#{frame.channel_id}", **context)
          else
            log.warn("Mesh reply unconfirmed frame=#{frame.id} channel=#{frame.channel_id}", **context)
          end
          delivery.merge(success: delivered, delivered: delivered, frame_id: frame.id)
        end

        def deliver_teams(attachment, route, frame, requested)
          receipt = route[:confirmation] || route[:teams].deliver(
            registry: @channel_registry, frame: frame, route: route, requested: requested
          )
          return rejected(:unconfirmed_delivery) unless receipt
          return rejected(:stale_session) unless current_session?(session: attachment.session)
          return rejected(:unmatched_reply) unless route[:teams].current?(registry: @channel_registry)
          return rejected(:unmatched_reply) if Legion::Gaia::BondRegistry.blocked?(identity: route[:identity])

          binding = @worker_routing.resolve(identity: route[:identity], tenant_id: route[:tenant_id])
          return rejected(:unmatched_reply) unless binding.equal?(route[:binding])

          publishing = true
          result = attachment.session.publish_receipt(receipt: receipt, worker_id: receipt[:worker_id])
          confirmed = result[:success] == true
          log.info("Mesh Teams delivery frame=#{frame.id} receipt_published=#{confirmed}")
          { success: confirmed, delivered: true, channel_id: :teams, frame_id: frame.id, receipt_published: confirmed }
        ensure
          yield receipt if publishing && !confirmed
        end

        def authorized_reply?(route, payload)
          identity = route[:identity]
          return false unless payload[:in_reply_to] == route[:id] && payload[:channel_id].to_sym == route[:channel_id]
          return false unless payload[:session_continuity_id] == route[:session_id]
          return false unless route[:binding][:worker_id] == payload[:worker_id]

          binding = @worker_routing.resolve(identity: identity, tenant_id: route[:binding][:tenant_id])
          return false unless binding.equal?(route[:binding])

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

        def unrouted(reason, **context)
          log.warn("Mesh input not routed reason=#{reason}", **context)
          { success: false, routed: false, reason: reason }
        end

        def rejected(reason)
          log.warn("Mesh reply rejected reason=#{reason}")
          { success: false, delivered: false, reason: reason }
        end
      end
    end
  end
end
