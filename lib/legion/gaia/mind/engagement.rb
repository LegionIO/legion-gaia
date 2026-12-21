# frozen_string_literal: true

require 'legion/extensions/agentic/social/initiative'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # The model proposes interpretations. The owner controls withdrawal and
      # the social policy controls whether to ask about a tentative reading.
      module Engagement
        include Legion::Logging::Helper

        OFFLINE = %w[unavailable provider_error provider_missing disabled busy timeout invalid_output invalid_request
                     route_denied unsafe_transport output_too_large input_too_large].freeze
        SUMMARY = %w[interpreted ineligible offline partial].freeze
        DIGEST = /\A[0-9a-f]{64}\z/

        def note_turn(conversation:, token:, result:, **)
          thread = (@context[:last_inputs] ||= [])
          thread.reject! { |entry| entry[:conversation] == conversation }
          thread << { conversation: conversation, id: token }
          thread.shift(thread.length - 32) if thread.length > 32

          totals = @context[:understanding] ||= { interpreted: 0, fallback: 0 }
          status = (result&.dig(:status) || :offline).to_s
          totals[:status] = SUMMARY.include?(status) ? status : 'offline'
          totals[status == 'interpreted' ? :interpreted : :fallback] += 1
          reason = result&.dig(:reason).to_s
          totals[:reason] = OFFLINE.include?(reason) ? reason : nil
        end

        def clarification(turn:, conversation:, enabled:, **)
          return unless enabled && turn && @context[:knowledge]
          return if turn[:withdrawal] || turn[:reaction]

          item = Legion::Extensions::Agentic::Memory::PartnerKnowledge.hypotheses(
            state: @context[:knowledge], scope: @scope, turn: turn, conversation: conversation, limit: 1
          ).first
          return unless item && !held?(item[:id])
          return unless relevant?(item, turn)

          decision = Legion::Extensions::Agentic::Social::Initiative.evaluate(
            agent_id: @store.agent_id, identity: @state[:owner], hypothesis: item,
            history: @context.fetch(:clarifications, []), enabled: enabled, now: Time.now.to_i
          )
          return unless decision[:eligible]

          { kind: 'clarification', fact_id: item[:id], topic_key: item[:domain],
            text: "Unconfirmed observation · #{item[:topic]}\n#{item[:value]}" }
        end

        def record_exposure!(item:, **)
          row = find_concept(item[:fact_id])
          unless row && row[:reason] && !held?(row[:id]) && item[:topic_key] == topic_digest(row)
            return { recorded: false }
          end

          contact(row, 'asked')
          { recorded: true }
        end

        def pending_preferences(**)
          knowledge.values_at(:facts, :hypotheses).flatten.filter_map do |row|
            row[:evidence_ids] if row[:kind] == 'preference' && held?(row[:id])
          end.flatten
        end

        private

        def rotate_dialogue!(token)
          @state[:history_epoch] = @store.digest(parts: ['dialogue', @state[:generation], token])
          initiative.invalidate!(token: token)
        end

        # An overlap on one common word does not establish that the person
        # changed back to a previous subject. A reference must have survived
        # the scoped relevance checks, or concern this exact human turn.
        def relevant?(row, turn)
          Array(turn[:relevant_ids]).include?(row[:id]) || row[:evidence_ids].include?(turn[:input_id])
        end

        def engagement_valid?
          return false if @context.key?(:work_epoch) && !digest?(@context[:work_epoch])

          holds = @context.fetch(:pending_removals, [])
          return false unless holds.is_a?(Array) && holds.size <= 64 && holds.uniq == holds
          return false unless holds.all? { |id| digest?(id) } && summary_valid?(@context[:understanding])

          rows = @context.fetch(:last_inputs, [])
          return false unless rows.is_a?(Array) && rows.size <= 32
          return false unless rows.all? { |row| row.is_a?(Hash) && digest?(row[:id]) && digest?(row[:conversation]) }

          Legion::Extensions::Agentic::Social::Initiative.valid_history?(
            history: @context.fetch(:clarifications, []), now: (2**63) - 1
          )
        end

        def digest?(value)
          value.is_a?(String) && value.ascii_only? && DIGEST.match?(value)
        end

        def summary_valid?(summary)
          return true if summary.nil?
          return false unless summary.is_a?(Hash) && SUMMARY.include?(summary[:status])
          return false if summary[:reason] && !OFFLINE.include?(summary[:reason])

          summary.values_at(:interpreted, :fallback).all? do |number|
            number.is_a?(Integer) && number.between?(0, @state[:observations])
          end
        end

        def antecedents(data, conversation)
          last = Array(@context[:last_inputs]).find { |row| row[:conversation] == conversation }
          return [] unless last

          event = data[:episodes].find { |row| row[:id] == last[:id] && row[:conversation] == conversation }
          Array(event&.dig(:fact_ids))
        end

        def topic_digest(row)
          canonical = row[:topic].unicode_normalize(:nfkc).downcase(:fold).gsub(/[[:space:]]+/, ' ').strip
          @store.digest(parts: [@scope, row[:kind], row[:scope], canonical])
        end

        def contact(row, event)
          events = @context[:clarifications] ||= []
          topic = topic_digest(row)
          events.reject! { |entry| entry[:id] == row[:id] && entry[:event] == event }
          events << { id: row[:id], domain: topic, event: event, at: Time.now.to_i }
          limit = Legion::Extensions::Agentic::Social::Initiative::MAX_HISTORY
          events.shift(events.size - limit) if events.size > limit
        end

        def revise_contacts(row, outcome)
          case outcome
          when 'corrected' then contact(row, 'corrected')
          when 'rejected' then contact(row, 'declined')
          when 'forgotten'
            @context[:clarifications]&.reject! { |entry| entry[:id] == row[:id] }
          end
        end

        def held?(id)
          Array(@context[:pending_removals]).include?(id)
        end

        def paused?(goal)
          initiative.paused?(goal: goal)
        end

        def mark_pending(rows)
          rows.map do |row|
            row = row.except(:artifact).merge(paused: true) if row[:need_id] && paused?(row)
            held?(row[:id]) ? row.merge(forget_pending: true) : row
          end
        end

        def process_removals(turn, minimum)
          forget, keep = Array(turn[:concepts]).partition { |item| item[:action] == 'forget' }
          forget.each do |item|
            next unless item[:ref] && item[:source] == 'explicit' && item[:confidence] >= minimum

            pending = @context[:pending_removals] ||= []
            pending << item[:ref] unless pending.include?(item[:ref]) || pending.size >= 64
            turn[:withdrawal] = true
          end
          keep.reject { |item| held?(item[:ref]) }
        end

        def retain(id, row, field)
          return { recorded: false, reason: :unknown_request } unless row && held?(id)

          @context[:pending_removals].delete(id)
          initiative.select_work
          { recorded: true, reason: :kept, field => row }
        end
      end
    end
  end
end
