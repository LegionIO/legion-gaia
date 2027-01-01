# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'concurrent/map'
require 'time'
require 'legion/extensions/mesh/helpers/gaia_router'
require 'legion/gaia/bond_registry'
require 'legion/gaia/mind/store'
require 'legion/gaia/sensory_buffer'
require 'legion/logging/helper'

module Legion
  module Gaia
    module Router
      # Mesh owns activation and transport. A local attachment is valid only
      # for one GAIA boot, including when the same worker ID is reused.
      class Bridge
        include Legion::Logging::Helper

        Attachment = ::Data.define(:session, :started_at, :pending)

        def initialize(managed: false, **)
          @managed = managed
          @attachment = Concurrent::AtomicReference.new
        end

        def start(**)
          current = @attachment.get
          return true if current&.session&.active?
          return false if current && !current.session

          starting = Legion::Gaia::Router::Bridge::Attachment.new(session: nil, started_at: Time.now.utc,
                                                                  pending: Concurrent::Map.new)
          return false unless @attachment.compare_and_set(current, starting)

          begin
            log.debug("Mesh bridge attaching managed=#{@managed}")
            session = attach
            if @attachment.compare_and_set(starting, starting.with(session: session))
              active = started?
              log.info("Mesh bridge attached active=#{active}")
              return active
            end

            # A stop during attachment cancels this particular Mesh session.
            session.close!
            log.debug('Mesh attachment cancelled reason=stopped')
            false
          ensure
            @attachment.compare_and_set(starting, nil)
          end
        end

        def stop(**)
          previous = @attachment.get_and_set(nil)
          previous&.pending&.clear
          yield if block_given?
          true
        ensure
          previous&.session&.close!
          log.info('Mesh bridge detached') if previous&.session
        end

        def started?(**)
          @attachment.get&.session&.active? == true
        end

        def current_session?(session:, **)
          !active_attachment(session).nil?
        end

        private

        def active_attachment(session = @attachment.get&.session)
          attachment = @attachment.get
          return unless session.equal?(attachment&.session) && session&.active?
          return if @managed && !Legion::Gaia.started?

          attachment if attachment.equal?(@attachment.get)
        end

        def remember(pending:, key:, route:)
          limit = Legion::Settings[:gaia][:tick][:signal_capacity]
          return false if pending.put_if_absent(key, route.freeze)

          if pending.size > limit
            removed = 0
            pending.each_pair do |id, value|
              break if pending.size <= limit
              next if id == key || value.instance_of?(Object)

              if value.is_a?(Hash)
                deadline = value[:expires_at] || value[:teams]&.expires_at
                next if deadline.is_a?(Integer) && deadline > Time.now.to_i
              end

              removed += 1 if pending.delete_pair(id, value)
            end
            if pending.size > limit
              pending.delete_pair(key, route)
              return :full
            end
            log.warn("Mesh routes evicted count=#{removed} capacity=#{limit}") if removed.positive?
          end
          route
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
