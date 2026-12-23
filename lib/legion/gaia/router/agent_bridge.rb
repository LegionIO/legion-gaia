# frozen_string_literal: true

require 'legion/gaia/input_frame'
require 'legion/gaia/output_frame'
require 'legion/gaia/router/bridge'
require 'legion/gaia/router/teams_delivery'
require 'legion/gaia/response_attribution'

module Legion
  module Gaia
    module Router
      class AgentBridge < Legion::Gaia::Router::Bridge
        include Legion::Logging::Helper

        attr_reader :worker_id

        def initialize(worker_id:, managed: false, store: nil, **)
          super(managed: managed)
          unless Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_worker_id?(worker_id: worker_id)
            raise ArgumentError, 'invalid GAIA worker ID'
          end

          @worker_id = worker_id.dup.freeze
          @store = store
        end

        def publish_output(frame = nil, output_frame: frame, advisory_id: nil, applied: nil, **)
          attachment = active_attachment
          return unpublished(:not_started) unless attachment
          return unpublished(:invalid_frame) unless output_frame.is_a?(Legion::Gaia::OutputFrame)

          key = output_frame.in_reply_to
          route = attachment.pending[key]
          return unpublished(:unmatched_reply) unless route.is_a?(Hash) && matches?(output_frame, route)
          return unpublished(:identity_blocked) if Legion::Gaia::BondRegistry.blocked?(identity: route[:identity])

          reservation = Object.new
          return unpublished(:unmatched_reply) unless attachment.pending.replace_pair(key, route, reservation)

          publish_reply(attachment, route, reservation, output_frame, advisory_id: advisory_id, applied: applied)
        end

        # Mesh accepts only a signed router envelope or its single-use Lite proof.
        # A receipt is never an input frame, a new observation or a human grade.
        def confirm_delivery(payload:, session:, **)
          return unconfirmed unless current_session?(session: session)
          return unconfirmed unless Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_receipt?(payload: payload)
          return unconfirmed unless payload[:worker_id] == @worker_id

          Legion::Gaia.with_active_operation(fallback: unconfirmed) do
            next unconfirmed unless current_session?(session: session)
            next unconfirmed unless Legion::Gaia.private_capability?(capability: :mesh)

            confirmed = Legion::Gaia::ResponseAttribution.confirm_teams(payload: payload, store: @store)
            log.info("Mesh Teams receipt frame=#{payload[:id]} confirmed=#{confirmed}")
            { success: confirmed, confirmed: confirmed }
          end
        end

        def ingest_from_payload(message = nil, payload: message, session: nil, **)
          return rejected(:gaia_not_started) unless Legion::Gaia.started?

          attachment = active_attachment(session)
          return rejected(:stale_session) unless attachment
          return rejected(:invalid_frame) unless valid_payload?(role: :agent, payload: payload)
          return rejected(:worker_mismatch) unless payload[:worker_id] == @worker_id

          routed_at = frame_time(payload[:routed_at])
          return rejected(:stale_session) unless routed_at&.between?(attachment.started_at, Time.now.utc)

          frame = input_frame(payload)
          return rejected(:invalid_frame) unless frame

          identity = authorized_identity(frame: frame)
          return rejected(:unauthorized_identity) unless identity

          expires = payload.dig(:metadata, :teams_delivery_v1)
          stage_input(frame, attachment, identity, payload[:route_token], expires_at: expires)
        end

        # Only the exact frame admitted by this attachment may commit.
        def staged_input?(input_frame:, session:, **)
          !staged_route(active_attachment(session), input_frame).nil?
        end

        def commit_reply!(input_frame:, session:, accepted:, **)
          return :not_committed unless accepted == true

          attachment = active_attachment(session)
          route = staged_route(attachment, input_frame)
          return :stale_session unless route

          committed = route.except(:input).freeze
          return :stale_session unless attachment.pending.replace_pair(input_frame.id, route, committed)

          :committed
        end

        private

        def unconfirmed
          { success: false, confirmed: false }
        end

        def staged_route(attachment, frame)
          return unless attachment

          route = attachment.pending[frame.id]
          route if route.is_a?(Hash) && route[:input].equal?(frame)
        end

        def input_route(frame:, identity:, token:, expires_at:)
          { input: frame, identity: identity, token: token.dup.freeze, channel_id: frame.channel_id,
            tenant_id: frame.auth_context[:tenant_id]&.dup&.freeze, expires_at: expires_at,
            conversation_id: frame.metadata[:conversation_id]&.dup&.freeze,
            exchange_id: frame.metadata[:exchange_id]&.dup&.freeze,
            session_id: frame.session_continuity_id&.dup&.freeze }
        end

        def stage_input(frame, attachment, identity, token, expires_at:)
          staged = input_route(frame: frame, identity: identity, token: token, expires_at: expires_at)
          saved = remember(pending: attachment.pending, key: frame.id, route: staged)
          return rejected(:pending_full) if saved == :full
          return rejected(:duplicate) unless saved

          # A commit replaces the staged entry, so cleanup cannot revoke it.
          begin
            context = { conv_id: staged[:conversation_id], exchange_id: staged[:exchange_id] }
            log.debug("Mesh input staged frame=#{frame.id} channel=#{frame.channel_id}", **context)
            return rejected(:stale_session) unless current_session?(session: attachment.session)

            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            result = Legion::Gaia.ingest(input_frame: frame, mesh_session: attachment.session)
            elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
            if result[:ingested] == true
              log.info("Mesh input admitted frame=#{frame.id} duration_ms=#{elapsed.round(3)}", **context)
            else
              log.warn("Mesh input refused frame=#{frame.id} reason=#{result[:reason]}", **context)
            end
            result.merge(success: result[:ingested] == true)
          ensure
            attachment.pending.delete_pair(frame.id, staged)
          end
        end

        def publish_reply(attachment, route, reservation, frame, advisory_id:, applied:)
          context = { conv_id: route[:conversation_id], exchange_id: route[:exchange_id] }
          log.debug("Mesh reply publishing frame=#{frame.id} channel=#{frame.channel_id}", **context)
          return unpublished(:not_started, **context) unless current_session?(session: attachment.session)

          unless applied.nil? && advisory_id.nil?
            ticket = delivery_ticket(route, frame)
            return unpublished(:invalid_delivery, **context) unless ticket

            proposal = Legion::Gaia::ResponseAttribution.reserve_teams(
              identity: route[:identity], route: route, frame: frame, ticket: ticket, advisory_id: advisory_id,
              applied: applied, store: @store
            )
            return unpublished(:unmatched_advisory, **context) unless proposal

            return unpublished(:stale_session, **context) unless current_session?(session: attachment.session)
          end
          payload = reply_payload(frame: frame, route: route, ticket: ticket)
          started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
          result = attachment.session.publish_output(frame: payload)
          return unpublished(result[:reason], **context) unless result[:success] == true

          elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
          log.info("Mesh reply published frame=#{frame.id} duration_ms=#{elapsed.round(3)}", **context)
          { success: true, published: true, frame_id: frame.id }
        ensure
          replacement = after_publication(result, route, ticket, proposal)
          attachment.pending.replace_pair(frame.in_reply_to, reservation, replacement)
        end

        def reply_payload(frame:, route:, ticket:)
          metadata = { identity: route[:identity] }
          metadata[:teams_delivery_v1] = ticket[:binding] if ticket
          frame.to_h.merge(
            worker_id: @worker_id, route_token: route[:token], created_at: frame.created_at.iso8601(9),
            session_continuity_id: route[:session_id], metadata: metadata
          )
        end

        def after_publication(result, route, ticket, proposal)
          return :published if result && result[:success] == true
          return route unless proposal

          refused = %i[no_transport not_started not_allowed untrusted_sender invalid_frame]
          return :uncertain unless result && refused.include?(result[:reason])

          released = Legion::Gaia::ResponseAttribution.release_teams(
            identity: route[:identity], ticket: ticket, proposal: proposal, store: @store
          )
          released ? route : :uncertain
        end

        def delivery_ticket(route, frame)
          return unless frame.channel_id == :teams && frame.metadata[:context_key] == 'global'
          return unless route[:expires_at].is_a?(Integer) && route[:expires_at] > Time.now.to_i
          return unless Legion::Gaia.private_capability?(capability: :mesh)

          binding = Legion::Gaia::Router::TeamsDelivery.binding_for(
            route: route, frame: frame, worker_id: @worker_id, token: route[:token], expires_at: route[:expires_at]
          )
          { id: frame.id, in_reply_to: frame.in_reply_to, worker_id: @worker_id,
            binding: binding, expires_at: route[:expires_at] }
        end

        def attach
          Legion::Extensions::Mesh::Helpers::GaiaRouter.attach(role: :agent, receiver: self, worker_id: @worker_id,
                                                               delivery_receipts: true)
        end

        def input_frame(payload)
          return unless payload.values_at(:device_context, :auth_context).compact.all?(Hash)

          capabilities = payload.fetch(:channel_capabilities, [])
          return unless capabilities.is_a?(Array) && capabilities.all? { |label| label?(label) }

          received_at = frame_time(payload[:received_at])
          return unless received_at

          metadata = (payload[:metadata] || {}).dup
          metadata.delete(:teams_delivery_v1)
          return if metadata[:source_type] && !label?(metadata[:source_type])

          metadata[:source_type] = metadata[:source_type].to_sym if metadata[:source_type]
          Legion::Gaia::InputFrame.new(
            id: payload[:id], content: payload[:content], content_type: payload[:content_type]&.to_sym || :text,
            channel_id: payload[:channel_id].to_sym, channel_capabilities: capabilities.map(&:to_sym),
            device_context: payload[:device_context] || {}, session_continuity_id: payload[:session_continuity_id],
            auth_context: payload[:auth_context] || {}, metadata: metadata, received_at: received_at,
            principal_id: payload[:principal_id]
          )
        end

        def matches?(frame, route)
          return false if route.key?(:input)
          return false unless route[:channel_id] == frame.channel_id && frame.metadata.is_a?(Hash)
          return false unless frame.metadata[:identity] == route[:identity]
          return false if frame.metadata[:proactive] || frame.metadata[:target_user]

          frame.session_continuity_id.nil? || frame.session_continuity_id == route[:session_id]
        end

        def rejected(reason)
          log.warn("Mesh input rejected reason=#{reason}")
          { success: false, ingested: false, reason: reason }
        end

        def unpublished(reason, **context)
          log.warn("Mesh reply unpublished reason=#{reason}", **context)
          { success: false, published: false, reason: reason }
        end
      end
    end
  end
end
