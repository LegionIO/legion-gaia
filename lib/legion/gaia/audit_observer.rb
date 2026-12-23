# frozen_string_literal: true

require 'singleton'
require 'legion/logging/helper'
require 'legion/gaia/bond_registry'
require 'legion/gaia/mind/store'
require 'legion/gaia/settings'
require 'legion/gaia/tracker_persistence'

module Legion
  module Gaia
    class AuditObserver
      include Singleton
      include Legion::Logging::Helper

      NO_EVENT = Object.new.freeze
      private_constant :NO_EVENT

      def initialize
        @user_prefs          = {}
        @tool_patterns       = {}
        @identity_tool_patterns = {}
        @mutex = Mutex.new
      end

      # Legacy producers passed the event as a hash or its named fields.
      # Extra transport options never participate in an explicit event.
      def process_event(payload = NO_EVENT, event: payload, **fields)
        event = fields if event.equal?(NO_EVENT)
        return unless event.is_a?(Hash)

        caller = event[:caller]
        requested_by = caller.is_a?(Hash) ? caller[:requested_by] : nil
        identity = nil
        if requested_by.is_a?(Hash) && requested_by[:type].to_s == 'human'
          identity = requested_by[:principal_id]
          unless Legion::Gaia::Mind::Store.valid_id?(value: identity)
            return { observed: false, reason: :unattributed_identity }
          end
        end

        config = Legion::Settings[:gaia]
        if identity && (config[:enabled] != true || config[:learning][:enabled] != true)
          return { observed: false, reason: :learning_paused }
        end

        if identity && !Legion::Gaia.private_capability?(capability: :learn)
          return { observed: false, reason: :contained }
        end

        if identity && Legion::Gaia::BondRegistry.blocked?(identity: identity)
          return { observed: false, reason: :identity_blocked }
        end

        @mutex.synchronize do
          record_routing_preference(event: event, identity: identity)
          record_tool_patterns(event: event, identity: identity)
        end
        log.debug("[gaia:audit_observer] action=observe tools=#{Array(event[:tools_used]).size}")
      end

      def user_preferences(caller_identity = nil, identity: caller_identity, **)
        return {} unless readable?(identity: identity)

        @mutex.synchronize do
          prefs = @user_prefs[identity]
          prefs ? prefs.merge(routing: prefs[:routing].dup) : {}
        end
      end

      def tool_patterns(**)
        @mutex.synchronize { @tool_patterns.transform_values(&:dup) }
      end

      def tool_patterns_for(caller_identity = nil, identity: caller_identity, **)
        return {} unless readable?(identity: identity)

        @mutex.synchronize { (@identity_tool_patterns[identity] || {}).transform_values(&:dup) }
      end

      def learned_data_for(caller_identity = nil, identity: caller_identity, **)
        return { routing_preference: nil, tool_predictions: {} } unless readable?(identity: identity)

        @mutex.synchronize do
          prefs = @user_prefs[identity] || {}
          {
            routing_preference: prefs[:routing]&.dup,
            tool_predictions: top_tools_for_identity(identity: identity)
          }
        end
      end

      def erase_partner!(identity:, **)
        @mutex.synchronize do
          @user_prefs.delete(identity)
          @identity_tool_patterns.delete(identity)
        end
      end

      def reset!(**)
        @mutex.synchronize do
          @user_prefs.clear
          @tool_patterns.clear
          @identity_tool_patterns.clear
        end
      end

      private

      def readable?(identity:)
        config = Legion::Settings[:gaia]
        config[:enabled] == true && config[:learning][:enabled] == true &&
          Legion::Gaia.private_capability?(capability: :read) &&
          !Legion::Gaia::BondRegistry.blocked?(identity: identity)
      end

      def record_routing_preference(event:, identity:, **)
        return unless identity && event[:routing].is_a?(Hash)

        provider = event.dig(:routing, :provider)
        return unless provider

        @user_prefs[identity] ||= { routing: {}, count: 0 }
        @user_prefs[identity][:routing] = {
          provider: provider,
          model: event.dig(:routing, :model),
          last_used: event[:timestamp]
        }
        @user_prefs[identity][:count] += 1
      end

      def record_tool_patterns(event:, identity:, **)
        return unless event[:tools_used].is_a?(Array)

        event[:tools_used].each do |tool|
          next unless tool.is_a?(Hash)

          name = tool[:name] || tool['name']
          next unless name

          patterns = identity ? (@identity_tool_patterns[identity] ||= {}) : @tool_patterns
          patterns[name] ||= { count: 0, last_used: nil }
          patterns[name][:count] += 1
          patterns[name][:last_used] = event[:timestamp]
        end
      end

      def top_tools_for_identity(identity:, **)
        patterns = @identity_tool_patterns[identity] || {}
        limit = Legion::Settings[:gaia][:advisory][:max_tool_predictions]
        patterns.sort_by { |_, value| -value[:count] }.first(limit).to_h.transform_values(&:dup)
      end
    end
  end
end
