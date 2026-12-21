# frozen_string_literal: true

require 'time'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class TickHistory
      include Legion::Logging::Helper

      def initialize
        @entries = []
        @mutex = Mutex.new
      end

      def record(tick_result:, identity: nil, conversation_id: nil, exchange_id: nil, **)
        return unless tick_result.is_a?(Hash) && tick_result[:results].is_a?(Hash)

        capacity = Legion::Settings[:gaia][:tick][:history_capacity]
        scope = { identity: identity, conversation_id: conversation_id, exchange_id: exchange_id }
                .transform_values { |value| value.nil? ? nil : value.to_s.dup.freeze }
        scope[:timestamp] = Time.now.utc.iso8601(3).freeze
        new_events = complete_phase_results(tick_result: tick_result).filter_map do |phase, data|
          phase_event(phase: phase, data: data, scope: scope)
        end
        @mutex.synchronize do
          @entries.concat(new_events)
          @entries.shift(@entries.size - capacity) if @entries.size > capacity
        end
      end

      def recent(limit: nil, identity: nil, conversation_id: nil, **)
        policy = Legion::Settings[:gaia][:tick]
        count = (limit.nil? ? policy[:history_limit] : limit.to_i).clamp(0, policy[:history_capacity])
        @mutex.synchronize do
          entries = @entries.last([@entries.size, policy[:history_capacity]].min)
          entries = entries.select { |entry| entry[:identity] == identity.to_s } unless identity.nil?
          unless conversation_id.nil?
            entries = entries.select do |entry|
              entry[:conversation_id] == conversation_id.to_s
            end
          end
          entries.last([entries.size, count].min).map(&:dup)
        end
      end

      def size
        @mutex.synchronize { @entries.size }
      end

      private

      def complete_phase_results(tick_result:)
        results = tick_result[:results].dup
        Array(tick_result[:phases_skipped]).each do |phase|
          results[phase] ||= { status: :budget_skipped, reason: :tick_budget_exhausted, meaningful: false }
        end
        (Array(tick_result[:phases_scheduled]) - results.keys).each do |phase|
          results[phase] = { status: :unavailable, reason: :missing_phase_result, meaningful: false }
        end
        results
      end

      def phase_event(phase:, data:, scope:)
        data = Legion::Gaia::PhaseWiring.normalize_phase_result(value: data)
        return unless data.is_a?(Hash)

        scope.merge(
          phase: phase.to_s.freeze,
          duration_ms: data[:elapsed_ms] || data[:duration_ms] || 0.0,
          status: Legion::Gaia::PhaseWiring.phase_status(result: data),
          meaningful: Legion::Gaia::PhaseWiring.meaningful_result?(result: data),
          reason: data[:reason],
          handlers: Array(data[:handlers]).map do |handler|
            { provider: handler[:provider],
              status: Legion::Gaia::PhaseWiring.phase_status(result: handler),
              reason: handler[:reason] }.freeze
          end.freeze
        ).freeze
      end
    end
  end
end
