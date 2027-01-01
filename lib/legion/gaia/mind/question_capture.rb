# frozen_string_literal: true

require 'legion/gaia/mind/retained_question'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      module QuestionCapture
        include Legion::Logging::Helper

        private

        def learn_observation!(state:, turn:, human:, phases:, measurements:, idle_clock:)
          profile = Legion::Gaia::Mind::Experience.new(store: @store, state: state, key: turn[:key])
          retained = retain_tick_questions!(state: state, context: profile.context, phases: phases,
                                            captured_event: turn[:input_id])
          # Recompute against the transaction's current baseline. Only a completed
          # phase contributes drift history, and the event key commits it once.
          if measurement(phases[:identity_entropy_check], :entropy)
            profile.session.check_entropy(observations: measurements)
          end
          observed = profile.learn_tick(results: phases, measurements: measurements)
          decision = profile.decide(task: turn[:domain], turn: turn)
          # A delayed tick can still contribute measurements, but its
          # conversation must not replace a newer contact in this project.
          if profile.context.dig(:last_inputs, -1, :id) == turn[:input_id]
            if idle_clock && !human[:private] && human[:context_key] == turn[:key]
              remember_idle_clock!(state: state, context_key: turn[:key], clock: idle_clock,
                                   conversation: turn[:conversation])
            else
              state.delete(:idle_schedule)
            end
          end
          result = { recorded: true, observation_count: observed.dig(:identity, :observation_count),
                     decision: decision.slice(:focus, :method, :reason, :status, :task) }
          result[:question_retention] = retained if retained&.any?
          result
        end

        def retain_tick_questions!(state:, context:, phases:, captured_event:, **)
          working = phases[:working_memory_integration]
          return [] unless completed_phase?(working) && working[:top_wonders].is_a?(Array)

          working[:top_wonders].filter_map do |wonder|
            retain_question!(state: state, context: context, wonder: wonder, captured_event: captured_event)
          end
        end

        def retain_question!(state:, context:, wonder:, captured_event:, **)
          return unless state[:contexts].include?(context)

          Legion::Gaia::Mind::RetainedQuestion.capture!(store: @store, context: context, wonder: wonder,
                                                        captured_event: captured_event)
        end
      end
    end
  end
end
