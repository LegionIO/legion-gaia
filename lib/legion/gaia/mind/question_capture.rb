# frozen_string_literal: true

require 'legion/gaia/mind/retained_question'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      module QuestionCapture
        include Legion::Logging::Helper

        QUESTION_RETENTION_REASONS = %i[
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
          if retained.is_a?(Array)
            result[:question_retention] = retained if retained.any?
            result[:question_retention_receipt] = retention_receipt(outcomes: retained)
          end
          result
        end

        def retain_tick_questions!(state:, context:, phases:, captured_event:, **)
          working = phases[:working_memory_integration]
          return unless completed_phase?(working) && working[:top_wonders].is_a?(Array)

          working[:top_wonders].map do |wonder|
            retain_question!(state: state, context: context, wonder: wonder, captured_event: captured_event) ||
              { retained: false, reason: :invalid_wonder, opaque_question_id: opaque_question_id(wonder: wonder) }
          end
        end

        def retain_question!(state:, context:, wonder:, captured_event:, **)
          return unless state[:contexts].include?(context)

          Legion::Gaia::Mind::RetainedQuestion.capture!(store: @store, context: context, wonder: wonder,
                                                        captured_event: captured_event)
        end

        def retention_receipt(outcomes:)
          values = outcomes.map { |outcome| retention_outcome(outcome: outcome) }.freeze
          { candidates: outcomes.size, outcomes: values }.freeze
        end

        def retention_outcome(outcome:)
          outcome = {} unless outcome.is_a?(Hash)
          retained = outcome[:retained] == true
          reason = outcome[:reason].to_s.to_sym
          reason = :invalid_wonder unless QUESTION_RETENTION_REASONS.include?(reason)
          question_id = outcome[:opaque_question_id] || outcome.dig(:source, :wonder_id)
          receipt = { retained: retained, reason: reason }
          receipt[:opaque_question_id] = question_id if opaque_question_id?(value: question_id)
          revision = outcome[:revision]
          receipt[:source_revision] = revision if revision.is_a?(String) && DIGEST.match?(revision)
          receipt.freeze
        end

        def opaque_question_id(wonder:)
          value = wonder[:wonder_id] if wonder.is_a?(Hash)
          value if opaque_question_id?(value: value)
        end

        def opaque_question_id?(value:)
          value.is_a?(String) && value.ascii_only? && OPAQUE_QUESTION_ID.match?(value)
        end
      end
    end
  end
end
