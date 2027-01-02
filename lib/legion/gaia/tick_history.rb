# frozen_string_literal: true

require 'time'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class TickHistory
      include Legion::Logging::Helper
      extend Legion::Logging::Helper

      QUESTION_RETENTION_REASONS = %w[
        captured
        already_retained
        invalid_wonder
        invalid_capture_event
        question_source_capacity
        question_conflict
        question_capacity
      ].freeze
      OPAQUE_QUESTION_ID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
      DIGEST = /\A[0-9a-f]{64}\z/

      def initialize
        @entries = {}
        @sequence = 0
        @mutex = Mutex.new
      end

      # Both diagnostic events and latest phase snapshots use insertion
      # order. Evict from the busiest owner first. Within that owner's share
      # retain the last interactive explanation ahead of idle maintenance.
      def self.trim!(entries:, capacity: Legion::Settings[:gaia][:tick][:history_capacity], **)
        overflow = entries.size - capacity
        return unless overflow.positive?

        owners = entries.keys.group_by(&:first)
        overflow.times do
          _, keys = owners.max_by { |owner, group| [group.size, owner.nil? ? 1 : 0] }
          preserve = keys.first[1] && keys.one? { |key| key[1] }
          entries.delete(keys.delete_at(preserve && keys.size > 1 ? 1 : 0))
        end
      end

      def record(tick_result:, identity: nil, conversation_id: nil, exchange_id: nil,
                 context_key: nil, **)
        return unless tick_result.is_a?(Hash) && tick_result[:results].is_a?(Hash)

        capacity = Legion::Settings[:gaia][:tick][:history_capacity]
        scope = { identity: identity, conversation_id: conversation_id, exchange_id: exchange_id }
                .transform_values { |value| value.nil? ? nil : value.to_s.dup.freeze }
        scope[:timestamp] = Time.now.utc.iso8601(3).freeze
        retention = question_retention(tick_result: tick_result)
        new_events = complete_phase_results(tick_result: tick_result).filter_map do |phase, data|
          phase_event(phase: phase, data: data, scope: scope, question_retention: retention)
        end
        @mutex.synchronize do
          project = (context_key || 'global').to_s.dup.freeze
          new_events.each do |event|
            @sequence += 1
            @entries[[scope[:identity], scope[:conversation_id], project, @sequence]] = event
          end
          self.class.trim!(entries: @entries, capacity: capacity)
        end
      end

      def recent(limit: nil, identity: nil, conversation_id: nil, context_key: nil, **)
        page(limit: limit, identity: identity, conversation_id: conversation_id, context_key: context_key)[:events]
      end

      # Counters describe the retained scope, independent of the page size.
      # The events and their summary are captured under one lock.
      def page(limit: nil, identity: nil, conversation_id: nil, context_key: nil, **)
        policy = Legion::Settings[:gaia][:tick]
        count = (limit.nil? ? policy[:history_limit] : limit.to_i).clamp(0, policy[:history_capacity])
        @mutex.synchronize do
          rows = selected(identity: identity, conversation_id: conversation_id, context_key: context_key)
          last = rows.reverse_each.find { |event| event[:status] == :completed && event[:meaningful] }
          summary = { counts: rows.map { |event| event[:status] }.tally, last_successful_at: last&.dig(:timestamp) }
          { events: rows.last([count, rows.size].min).map(&:dup), summary: summary }
        end
      end

      def erase_identity!(identity:, context_key: nil, **)
        return if identity.to_s.empty?

        @mutex.synchronize do
          @entries.delete_if do |(owner, _, project, _), _|
            owner == identity.to_s && (!context_key || context_key == project)
          end
        end
      end

      def size
        @mutex.synchronize do
          self.class.trim!(entries: @entries)
          @entries.size
        end
      end

      private

      def selected(identity:, conversation_id:, context_key:)
        self.class.trim!(entries: @entries)
        @entries.filter_map do |(owner, thread, project, _), entry|
          next if identity && owner != identity.to_s
          next if conversation_id && thread != conversation_id.to_s
          next if context_key && project != context_key

          entry
        end
      end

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

      def phase_event(phase:, data:, scope:, question_retention:)
        data = Legion::Gaia::PhaseWiring.normalize_phase_result(value: data)
        return unless data.is_a?(Hash)

        event = scope.merge(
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
        )
        if phase.to_sym == :working_memory_integration && question_retention
          event[:question_retention] = question_retention
        end
        event.freeze
      end

      def question_retention(tick_result:)
        receipt = tick_result.dig(:individuality, :question_retention_receipt)
        return unless receipt.is_a?(Hash)

        candidates = receipt[:candidates]
        outcomes = receipt[:outcomes]
        return unless candidates.is_a?(Integer) && candidates.between?(0, 64)
        return unless outcomes.is_a?(Array) && outcomes.size == candidates

        safe = outcomes.map { |outcome| retention_outcome(outcome: outcome) }
        { candidates: candidates, outcomes: safe.freeze }.freeze
      end

      def retention_outcome(outcome:)
        outcome = {} unless outcome.is_a?(Hash)
        reason = outcome[:reason].to_s
        reason = 'invalid_wonder' unless QUESTION_RETENTION_REASONS.include?(reason)
        receipt = { retained: outcome[:retained] == true, reason: reason }
        id = outcome[:opaque_question_id]
        receipt[:opaque_question_id] = id if id.is_a?(String) && OPAQUE_QUESTION_ID.match?(id)
        revision = outcome[:source_revision]
        receipt[:source_revision] = revision if revision.is_a?(String) && DIGEST.match?(revision)
        receipt.freeze
      end
    end
  end
end
