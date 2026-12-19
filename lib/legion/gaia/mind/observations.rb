# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class Mind
      module Observations
        include Legion::Logging::Helper

        # The phase is a preview. A failed or interrupted tick must not leave
        # an entropy sample behind without its corresponding baseline update.
        def identity_check(identity:, signals:, prior_results:, **)
          human, = observed_turn(identity, signals, prior_results)
          return { status: :skipped, meaningful: false, reason: :no_observations } unless human

          state = @store.read(identity: identity)
          return { status: :skipped, reason: :unfamiliar } unless state

          measurements = features(human, prior_results)
          experience(state, nil).session.check_entropy(observations: measurements)
        end

        def complete_tick(identity:, signals:, results:, conversation_id:, exchange_id:, **)
          human, turn = observed_turn(identity, signals, results)
          return unless human && human.values_at(:conversation_id, :exchange_id) == [conversation_id, exchange_id]

          measurements = features(human, results)
          return if measurements.empty?

          event = ['tick', conversation_id, exchange_id]
          @store.update(identity: identity, event: event) do |state, _token|
            profile = Legion::Gaia::Mind::Experience.new(store: @store, state: state, key: turn[:key])
            # Recompute against the transaction's current baseline. Only a completed
            # phase contributes drift history, and the event key commits it once.
            if measurement(results[:identity_entropy_check], :entropy)
              profile.session.check_entropy(observations: measurements)
            end
            observed = profile.learn_tick(results: results, measurements: measurements)
            decision = profile.decide(task: turn[:domain], turn: turn)
            { recorded: true, observation_count: observed.dig(:identity, :observation_count),
              decision: decision.slice(:focus, :method, :reason, :status, :task) }
          end
        end

        private

        def observed_turn(identity, signals, results)
          return unless results.is_a?(Hash) && signals.is_a?(Array) && signals.size == 1
          return unless Legion::Gaia::Mind::Store.valid_id?(value: identity)
          return if results.values.any? { |phase| phase.is_a?(Hash) && phase[:reason] == :gaia_shutting_down }

          human = signals.first
          return unless human.is_a?(Hash) && human[:source_type] == :human_direct
          return unless human.values_at(:identity, :principal_id).compact.uniq == [identity]

          turn = @turns[turn_key(identity, human[:conversation_id], human[:exchange_id])]
          [human, turn] if turn
        end

        def measurement(phase, field)
          return unless completed_phase?(phase)

          value = phase[field]
          return unless value.is_a?(Integer) || (value.is_a?(Float) && value.finite?)

          value if value.between?(0, 1)
        end

        def completed_phase?(phase)
          phase.is_a?(Hash) && phase[:status] == :completed && phase[:meaningful] == true &&
            phase[:success] != false && !phase[:error]
        end

        def attended?(human, attention)
          return true unless attention
          return false unless completed_phase?(attention) && attention[:filtered].is_a?(Array)

          fields = %i[source_type identity principal_id conversation_id exchange_id]
          attention[:filtered].any? { |item| item.is_a?(Hash) && item.values_at(*fields) == human.values_at(*fields) }
        end

        def features(human, results)
          text = human[:value]
          return {} unless text.is_a?(String) && text.valid_encoding? && text.encoding.ascii_compatible?

          sample = text[0, Legion::Gaia.settings[:learning][:context][:observation_characters]].strip
          return {} if sample.empty?

          words = sample.downcase.scan(/[[:alnum:]]+/)
          features = {}
          features[:vocabulary_patterns] = words.uniq.length.fdiv(words.length) if words.any?
          # Affect reports the agent's normalized arousal for the attended signal.
          arousal = measurement(results[:emotional_evaluation], :arousal)
          features[:emotional_response] = arousal if arousal && attended?(human, results[:sensory_processing])
          instant = human[:received_at]
          features[:temporal_patterns] = instant.getutc.hour.fdiv(24) if instant.is_a?(Time)
          features
        end
      end
    end
  end
end
