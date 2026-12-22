# frozen_string_literal: true

require 'legion/gaia/tick_history'
require 'legion/logging/helper'

module Legion
  module Gaia
    # Registry owns the lock and lifetime. The latest result in one project
    # cannot shadow a different project's idle decision or last conversation.
    module RegistryTickResults
      include Legion::Logging::Helper

      def tick_result_for(identity:, conversation_id:, context_key: nil, generation: nil, **)
        @mutex.synchronize do
          Legion::Gaia::TickHistory.trim!(entries: @tick_results)
          result = @tick_results[[identity&.to_s, conversation_id&.to_s, context_key || 'global']]
          next unless result
          next if generation && generation != result[:generation]

          ::Marshal.load(::Marshal.dump(result[:value]))
        end
      end

      def clear_tick_results!(identity:, context_key: nil, **)
        @mutex.synchronize do
          @pending_outcomes[identity]&.delete_if { |_, item| !context_key || item[:context_key] == context_key }
          @tick_results.delete_if do |(owner, _, project), _|
            owner == identity.to_s && (!context_key || project == context_key)
          end
        end
      end

      private

      def remember_snapshot!(snapshot:, identity:, conversation_id:, context_key:, generation:)
        key = [identity, conversation_id, context_key || 'global'].map { |part| part.to_s.dup.freeze unless part.nil? }
        @tick_results.delete(key)
        @tick_results[key] = { generation: generation&.dup&.freeze, value: snapshot }
        Legion::Gaia::TickHistory.trim!(entries: @tick_results)
      end
    end
  end
end
