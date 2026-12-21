# frozen_string_literal: true

require 'time'
require 'legion/extensions/mesh/helpers/gaia_router'
require 'legion/gaia/bond_registry'
require 'legion/gaia/mind/store'
require 'legion/gaia/sensory_buffer'
require 'legion/gaia/tracker_persistence'
require 'legion/logging/helper'

module Legion
  module Gaia
    module Router
      # Mesh owns activation and transport. A local attachment is valid only
      # for one GAIA boot, including when the same worker ID is reused.
      class Bridge
        include Legion::Logging::Helper

        def initialize(managed: false, **)
          @managed = managed
          @pending = {}
        end

        def start(**)
          Legion::Gaia::TrackerPersistence.write_lock.synchronize do
            return true if started?

            @pending.clear
            @started_at = Time.now.utc
            @session = attach
            started?
          end
        end

        def stop(**)
          Legion::Gaia::TrackerPersistence.write_lock.synchronize do
            session = @session
            @session = nil
            @pending.clear
            session&.close!
            true
          end
        end

        def started?(**)
          @session&.active? == true
        end
        alias started started?

        def current_session?(session:, **)
          !session.nil? && session.equal?(@session) && session.active? && (!@managed || Legion::Gaia.started?)
        end

        private

        def remember(key:, route:)
          limit = Legion::Settings[:gaia][:tick][:signal_capacity]
          @pending[key] = route
          (@pending.size - limit).times { @pending.shift }
        end

        def authorized_identity(frame:)
          return unless frame.resolved_principal_id || %w[slack teams].include?(frame.channel_id.to_s)

          identity = frame.authenticated_identity
          return unless Legion::Gaia::Mind::Store.valid_id?(value: identity)
          return if frame.auth_context[:principal_id] && frame.auth_context[:principal_id] != identity
          return if Legion::Gaia::BondRegistry.blocked?(identity: identity)

          identity.dup.freeze
        end

        def valid_payload?(role:, payload:)
          return false unless Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_frame?(role: role, payload: payload)
          return false unless Legion::Gaia::Mind::Store.valid_id?(value: payload[:id])
          return false unless label?(payload[:channel_id])
          return false if payload[:content_type] && !label?(payload[:content_type])

          payload[:session_continuity_id].nil? || payload[:session_continuity_id].is_a?(String)
        end

        def label?(value)
          (value.is_a?(String) || value.is_a?(Symbol)) && value.to_s.match?(%r{\A[[:alnum:]_./-]{1,128}\z})
        end

        def frame_time(value)
          Time.iso8601(value) if value.is_a?(String)
        rescue ArgumentError => e
          handle_exception(e, level: :warn, operation: 'gaia.router.invalid_time')
          nil
        end
      end
    end
  end
end
