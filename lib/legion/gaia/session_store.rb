# frozen_string_literal: true

require 'securerandom'
require 'legion/logging/helper'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class SessionStore
      include Legion::Logging::Helper

      Session = ::Data.define(:id, :identity, :channel_history, :created_at, :last_active_at) do
        def initialize(identity:, id: SecureRandom.uuid, channel_history: [],
                       created_at: Time.now.utc, last_active_at: Time.now.utc, **)
          super(id: id.dup.freeze, identity: identity.dup.freeze, channel_history: channel_history.dup.freeze,
                created_at: created_at, last_active_at: last_active_at)
        end
      end

      def initialize(ttl: Legion::Settings[:gaia][:session][:ttl], **)
        @sessions = {}
        @identity_index = {}
        @ttl = ttl
        @mutex = Mutex.new
      end

      def find_or_create(identity:, session_continuity_id: nil, **)
        normalized = identity.to_s
        if normalized.strip.empty?
          log.warn('Session refused reason=missing_identity')
          raise ArgumentError, 'identity is required'
        end

        session, action = @mutex.synchronize do
          continuity = @sessions[session_continuity_id]
          session_id = if continuity && continuity.identity == normalized
                         continuity.id
                       else
                         @identity_index[normalized]
                       end

          if session_id && @sessions[session_id]
            current = @sessions[session_id]
            next [current, :reused] unless expired?(current)

            remove_unlocked(session_id)
          end

          created = Legion::Gaia::SessionStore::Session.new(identity: normalized)
          @sessions[created.id] = created
          @identity_index[created.identity] = created.id
          [created, current ? :expired_replaced : :created]
        end
        if action == :reused
          log.debug("Session reused session_id=#{session.id} channels=#{session.channel_history.size}")
        else
          log.info("Session action=#{action} session_id=#{session.id} ttl=#{@ttl}")
        end
        session
      end

      def touch(id = nil, session_id: id, channel_id: nil, **)
        updated = @mutex.synchronize do
          session = @sessions[session_id]
          next unless session

          history = channel_id ? (session.channel_history + [channel_id]).uniq : session.channel_history
          @sessions[session_id] = Legion::Gaia::SessionStore::Session.new(
            id: session.id,
            identity: session.identity,
            channel_history: history,
            created_at: session.created_at,
            last_active_at: Time.now.utc
          )
        end
        if updated
          log.debug("Session touched session_id=#{updated.id} channel=#{channel_id}")
        else
          log.warn("Session touch refused channel=#{channel_id} reason=unknown_session")
        end
        updated
      end

      def session(id = nil, session_id: id, **)
        @mutex.synchronize { @sessions[session_id] }
      end

      alias get session

      def remove(id = nil, session_id: id, **)
        removed = @mutex.synchronize { remove_unlocked(session_id) }
        log.info("Session removed session_id=#{removed.id}") if removed
        removed
      end

      def size
        @mutex.synchronize { @sessions.size }
      end

      def prune_expired
        count = @mutex.synchronize do
          expired_ids = @sessions.select { |_, s| expired?(s) }.keys
          expired_ids.each { |id| remove_unlocked(id) }
          expired_ids.size
        end
        log.info("Expired sessions removed count=#{count}") if count.positive?
        count
      end

      def erase_partner!(identity:, **)
        result = @mutex.synchronize do
          normalized = identity.to_s
          session_id = @identity_index[normalized]
          removed = remove_unlocked(session_id) if session_id
          { erased: true, count: removed ? 1 : 0, durable: false }
        end
        log.info("Partner sessions erased count=#{result[:count]}")
        result
      end

      private

      def expired?(session)
        (Time.now.utc - session.last_active_at) > @ttl
      end

      def remove_unlocked(session_id)
        session = @sessions.delete(session_id)
        @identity_index.delete(session.identity) if session && @identity_index[session.identity] == session_id
        session
      end
    end
  end
end
