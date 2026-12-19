# frozen_string_literal: true

require 'legion/gaia/input_frame'
require 'legion/gaia/output_frame'
require 'legion/gaia/router/bridge'

module Legion
  module Gaia
    module Router
      class AgentBridge < Legion::Gaia::Router::Bridge
        include Legion::Logging::Helper

        attr_reader :worker_id

        def initialize(worker_id:, managed: false, **)
          super(managed: managed)
          unless Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_worker_id?(worker_id: worker_id)
            raise ArgumentError, 'invalid GAIA worker ID'
          end

          @worker_id = worker_id.dup.freeze
        end

        def publish_output(output_frame:, **)
          reservation = Object.new
          session, route = Legion::Gaia::TrackerPersistence.write_lock.synchronize do
            return unpublished(:not_started) unless current_session?(session: @session)
            return unpublished(:invalid_frame) unless output_frame.is_a?(Legion::Gaia::OutputFrame)

            route = @pending[output_frame.in_reply_to]
            return unpublished(:unmatched_reply) unless route.is_a?(Hash) && matches?(output_frame, route)
            return unpublished(:identity_blocked) if Legion::Gaia::BondRegistry.blocked?(identity: route[:identity])

            @pending[output_frame.in_reply_to] = reservation
            [@session, route]
          end

          publish_reply(session, route, reservation, output_frame)
        end

        def ingest_from_payload(payload:, session: nil, **)
          return rejected(:gaia_not_started) unless Legion::Gaia.started?
          return rejected(:stale_session) unless current_session?(session: session)
          return rejected(:invalid_frame) unless valid_payload?(role: :agent, payload: payload)
          return rejected(:worker_mismatch) unless payload[:worker_id] == @worker_id

          routed_at = frame_time(payload[:routed_at])
          return rejected(:stale_session) unless routed_at&.between?(@started_at, Time.now.utc)

          frame = input_frame(payload)
          return rejected(:invalid_frame) unless frame

          identity = authorized_identity(frame: frame)
          return rejected(:unauthorized_identity) unless identity

          stage_input(frame, session, identity, payload[:route_token])
        end

        # Only the exact frame admitted by this attachment may commit. These
        # checks run inside the same write lock as GAIA's input route and signal.
        def staged_input?(input_frame:, session:, **)
          return false unless current_session?(session: session)

          route = @pending[input_frame.id]
          route.is_a?(Hash) && route[:input].equal?(input_frame)
        end

        def commit_reply!(input_frame:, session:, accepted:, **)
          return :not_committed unless accepted == true && Legion::Gaia::TrackerPersistence.write_lock.mon_owned?
          return :stale_session unless staged_input?(input_frame: input_frame, session: session)

          @pending[input_frame.id] = @pending.fetch(input_frame.id).except(:input)
          :committed
        end

        private

        def stage_input(frame, session, identity, token)
          staged = { input: frame, identity: identity, token: token.dup.freeze, channel_id: frame.channel_id,
                     session_id: frame.session_continuity_id&.dup&.freeze }
          lock = Legion::Gaia::TrackerPersistence.write_lock
          lock.synchronize do
            return rejected(:stale_session) unless current_session?(session: session)
            return rejected(:duplicate) if @pending.key?(frame.id)

            remember(key: frame.id, route: staged)
          end

          # Interpretation may use a provider. Leave the lock before entering
          # GAIA and clean up only this reservation if the input never committed.
          begin
            result = Legion::Gaia.ingest(input_frame: frame, mesh_session: session)
            result.merge(success: result[:ingested] == true)
          ensure
            lock.synchronize { @pending.delete(frame.id) if @pending[frame.id].equal?(staged) }
          end
        end

        def publish_reply(session, route, reservation, frame)
          payload = frame.to_h.merge(
            worker_id: @worker_id, route_token: route[:token], created_at: frame.created_at.iso8601(9),
            session_continuity_id: route[:session_id], metadata: { identity: route[:identity] }
          )
          result = session.publish_output(frame: payload)
          return unpublished(result[:reason]) unless result[:success] == true

          { success: true, published: true, frame_id: frame.id }
        ensure
          # A failed attempt may restore only its own outstanding route. On
          # success retain the bounded ID history without its private token.
          Legion::Gaia::TrackerPersistence.write_lock.synchronize do
            if @session.equal?(session) && @pending[frame.in_reply_to].equal?(reservation)
              @pending[frame.in_reply_to] = result && result[:success] == true ? nil : route
            end
          end
        end

        def attach
          Legion::Extensions::Mesh::Helpers::GaiaRouter.attach(role: :agent, receiver: self, worker_id: @worker_id)
        end

        def input_frame(payload)
          return unless payload.values_at(:device_context, :auth_context).compact.all?(Hash)

          capabilities = payload.fetch(:channel_capabilities, [])
          return unless capabilities.is_a?(Array) && capabilities.all? { |label| label?(label) }

          received_at = frame_time(payload[:received_at])
          return unless received_at

          metadata = (payload[:metadata] || {}).dup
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
          { success: false, ingested: false, reason: reason }
        end

        def unpublished(reason)
          { success: false, published: false, reason: reason }
        end
      end
    end
  end
end
