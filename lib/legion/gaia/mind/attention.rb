# frozen_string_literal: true

require 'legion/extensions/agentic/language/partner_signals'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      module Attention
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        TASKS = (Legion::Extensions::Agentic::Language::PartnerSignals::DOMAINS - ['general']).map(&:to_sym).freeze
        Evidence = ::Data.define(:generation, :event_id, :context_key, :domain, :domain_count, :wonders, :outcomes)

        def self.valid_counts?(context:, **)
          counts = context.fetch(:domain_counts, {})
          counts.is_a?(Hash) && (counts.keys - TASKS).empty? &&
            counts.values.all? { |count| count.is_a?(Integer) && count.positive? }
        end

        # A current read observes corrections made since input admission, even
        # when the human turn has spent time in the sensory queue.
        def attention_evidence(identity:, signals:, observation:, **)
          human, turn = observed_turn(identity, signals, {})
          return unless attention_turn?(human: human, turn: turn, observation: observation)

          state = @store.read(identity: identity)
          return unless current_turn?(state: state, turn: turn)

          context = state[:contexts].find { |row| row[:key] == turn[:key] }
          return unless context && context[:domain_counts] && !context[:pending_removals]&.any?

          agenda = Legion::Gaia::Mind::Agenda.new(agent_id: @store.agent_id, state: state, context: context,
                                                  store: @store)
          decision = agenda.decide(task: turn[:observed_domain])
          Evidence.new(generation: turn[:generation], event_id: turn[:input_id], context_key: turn[:key],
                       domain: turn[:observed_domain], domain_count: turn[:domain_count],
                       wonders: active_focus(decision: decision),
                       outcomes: method_evidence(agenda: agenda, decision: decision))
        end

        private

        def attention_turn?(human:, turn:, observation:, **)
          return false unless turn&.key?(:domain_count) && !human[:private] && observation.is_a?(Hash)
          return false unless human[:context_key] == turn[:key]
          return false unless human[:domain] == turn.fetch(:admitted_domain, turn[:observed_domain])
          return false unless observation.values_at(:identity, :conversation_id, :observed_exchange_id) ==
                              human.values_at(:identity, :conversation_id, :exchange_id)

          observation.values_at(:event_id, :context_key, :generation) == turn.values_at(:input_id, :key, :generation)
        end

        def active_focus(decision:, **)
          goal = decision[:goal]
          return [] unless goal && goal[:status] == 'active' && goal[:domain] == decision[:task]
          return [] unless goal[:evidence_ids].any?

          [{ domain: goal[:domain], salience: goal[:priority] }.freeze].freeze
        end

        def method_evidence(agenda:, decision:, **)
          return [] unless decision[:method] && decision.dig(:goal, :status) == 'active'

          scope = decision.values_at(:task, :focus, :method)
          eligible = decision[:method_evidence_ids]
          agenda.method_outcomes.filter_map do |row|
            next unless row[:source] == 'verified' && eligible.include?(row[:id])
            next unless row.values_at(:task, :focus, :method) == scope && [true, false].include?(row[:success])

            { event_id: row[:id], direction: row[:success] ? :support : :contradict }.freeze
          end.freeze
        end

        # Count each committed turn once. A queued tick must see its own
        # prior count even if another message has already been admitted.
        def record_domain!(context:, turn:, changed:, **)
          if changed || turn[:withdrawal] || turn[:clarification] == 'withdrawn'
            context.delete(:domain_counts)
            return
          end
          return if turn[:routing_only]

          task = TASKS.find { |key| key.to_s == turn[:observed_domain] }
          return unless task

          if domain_revoked?(turn: turn)
            context[:domain_counts]&.delete(task)
            return
          end

          counts = context[:domain_counts] ||= {}
          turn[:domain_count] = counts.fetch(task, 0)
          counts[task] = turn[:domain_count] + 1
        end

        def domain_revoked?(turn:, **)
          return false if turn[:routing_only]

          turn[:signals].any? { |signal| signal[:veto] || signal[:kind] == 'revoked' }
        end

        # Invalidate the queued projection only after the revocation commits.
        # Keep the human event available for the other independent measurements.
        def discard_domain_counts!(turns:, key:, delayed:, **)
          turn = turns.fetch(key)
          return if turn[:routing_only]

          revoked = domain_revoked?(turn: turn)
          return unless revoked || (delayed && turn.key?(:domain_count))

          scope = turn.values_at(:key, :observed_domain)
          turns.each do |id, queued|
            next unless id.first == key.first && queued.values_at(:key, :observed_domain) == scope

            # Cache publication can interleave. Respect the database commit order.
            if revoked && queued.key?(:domain_count) && queued[:observations] < turn[:observations]
              turns[id] = queued.except(:domain_count).freeze
            elsif !revoked && queued[:observations] > turn[:observations] && domain_revoked?(turn: queued)
              turns[key] = turn.except(:domain_count).freeze
              break
            end
          end
        end
      end
    end
  end
end
