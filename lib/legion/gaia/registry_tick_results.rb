# frozen_string_literal: true

require 'legion/gaia/tick_history'
require 'legion/logging/helper'

module Legion
  module Gaia
    # Advisory reads the last published result without joining discovery or
    # a scheduler callback. Decode only the exchange this request can use.
    module RegistryTickResults
      include Legion::Logging::Helper

      def tick_result_for(identity:, conversation_id:, context_key: nil, generation: nil, exchange_id: nil, **)
        key = [identity&.to_s, conversation_id&.to_s, context_key || 'global']
        result = published_ticks[key]
        return unless result
        return if generation && generation != result[:generation]
        return if exchange_id && exchange_id.to_s != result[:value][:exchange_id].to_s

        ::Marshal.load(::Marshal.dump(result[:value]))
      end

      def clear_tick_results!(identity:, context_key: nil, **)
        @mutex.synchronize do
          @pending_outcomes[identity]&.delete_if { |_, item| !context_key || item[:context_key] == context_key }
          @scopes.dig(identity, :phase_state, :curiosity)&.each_pair do |key, entry|
            if !context_key || key[2] == context_key
              @scopes.dig(identity, :phase_state, :curiosity).delete_pair(key,
                                                                          entry)
            end
          end
          forget_snapshots!(identity: identity, context_key: context_key)
        end
      end

      private

      def published_ticks
        results = @tick_results.get
        capacity = Legion::Settings[:gaia][:tick][:history_capacity]
        return results if results.size <= capacity

        @tick_results.update do |current|
          next current if current.size <= capacity

          entries = current.dup
          Legion::Gaia::TickHistory.trim!(entries: entries, capacity: capacity)
          entries.freeze
        end
      end

      def forget_snapshots!(identity:, context_key: nil, **)
        @tick_results.update do |current|
          current.reject do |(owner, _, project), _|
            owner == identity.to_s && (!context_key || project == context_key)
          end.freeze
        end
      end

      def remember_snapshot!(snapshot:, identity:, conversation_id:, context_key:, generation:)
        key = [identity, conversation_id, context_key || 'global'].map { |part| part.to_s.dup.freeze unless part.nil? }
        entry = { generation: generation&.dup&.freeze, value: snapshot }.freeze
        capacity = Legion::Settings[:gaia][:tick][:history_capacity]
        @tick_results.update do |current|
          entries = current.except(key)
          entries[key.freeze] = entry
          Legion::Gaia::TickHistory.trim!(entries: entries, capacity: capacity)
          entries.freeze
        end
      end
    end
  end
end
