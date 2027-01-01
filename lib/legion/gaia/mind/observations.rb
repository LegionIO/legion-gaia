# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/mind/attention'
require 'legion/gaia/mind/dream_review'
require 'legion/gaia/mind/dream_evidence'
require 'legion/gaia/mind/idle_schedule'
require 'legion/gaia/mind/question_capture'
require 'legion/gaia/mind/inquiry_results'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class Mind
      module Observations
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::QuestionCapture
        include Legion::Gaia::Mind::InquiryResults
        include Legion::Gaia::Mind::Attention
        include Legion::Gaia::Mind::DreamReview
        include Legion::Gaia::Mind::DreamEvidence
        include Legion::Gaia::Mind::IdleSchedule

        # Read the accepted model of this partnership again at dream time.
        # Corrections, holds and erasure supersede the original human turn.
        def dream_context(identity:, context_key:, pursue: false, **)
          state = @store.read(identity: identity)
          profile = dream_profile(state: state, context_key: context_key)
          return unless profile

          project_dream(identity: identity, state: state, profile: profile, context_key: context_key, pursue: pursue)
        end

        def project_dream(identity:, state:, profile:, context_key:, pursue:, **)
          partner = profile.partnership
          report = partner.report(check_sources: true)
          plan = profile.agenda.review
          agenda = dream_agenda(profile: profile, goal: plan[:selected])
          review, = dream_review(profile: profile, goal: plan[:selected], owner: state[:owner], evidence: agenda,
                                 pursue: pursue)
          evidence, feedback, access, source_occurrences = dream_evidence(identity: identity, state: state,
                                                                          profile: profile, report: report,
                                                                          agenda: agenda)
          inquiry = elect_dream_inquiry(partner: partner, report: report, plan: plan, context: profile.context,
                                        evidence: evidence, source_occurrences: source_occurrences)
          if evidence.empty?
            log.debug { "[gaia] action=dream_context scope=#{context_key} status=skipped reason=no_dream_content" }
            return
          end

          preview, prior = dream_preview_input(identity: identity, state: state, profile: profile, plan: plan,
                                               review: review, constraints: { feedback: feedback, access: access },
                                               evidence: evidence, source_occurrences: source_occurrences,
                                               inquiry: inquiry)
          dream_preview(profile: profile, plan: plan, report: report, prior: prior, preview: preview,
                        generation: state[:generation])
        end
        private :project_dream

        # The phase is a preview. A failed or interrupted tick must not leave
        # an entropy sample behind without its corresponding baseline update.
        def identity_check(identity:, signals:, prior_results:, **)
          human, turn, phases = observed_turn(identity, signals, prior_results)
          return { status: :skipped, meaningful: false, reason: :no_observations } unless human

          state = @store.read(identity: identity)
          return { status: :skipped, reason: :unfamiliar } unless current_turn?(state: state, turn: turn)

          measurements = live_measurements(state: state, turn: turn, human: human, results: phases)
          return { status: :skipped, reason: :no_observations } unless measurements&.any?

          log.debug(conv_id: human[:conversation_id], exchange_id: human[:exchange_id]) do
            "action=identity_check status=preview signals=#{signals.size} measurements=#{measurements.size}"
          end
          experience(state, nil).session.check_entropy(observations: measurements)
        end

        def complete_tick(identity:, signals:, results:, conversation_id:, exchange_id:, idle_clock: nil, **)
          human, turn, phases = observed_turn(identity, signals, results)
          return unless human && human.values_at(:conversation_id, :exchange_id) == [conversation_id, exchange_id]

          started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)
          event = ['tick', conversation_id, exchange_id]
          result = @store.update(identity: identity, event: event) do |state, _token|
            next { recorded: false, reason: :stale_turn } unless current_turn?(state: state, turn: turn)

            measurements = live_measurements(state: state, turn: turn, human: human, results: phases, consume: true)
            next { recorded: false, reason: :stale_turn } unless measurements

            learn_observation!(state:, turn:, human:, phases:, measurements:, idle_clock:)
          end
          elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - started
          if result[:recorded]
            log.info("action=complete_tick conversation_id=#{conversation_id} exchange_id=#{exchange_id} " \
                     "signals=#{signals.size} phases=#{phases.size} observations=#{result[:observation_count]} " \
                     "duration_ms=#{elapsed}", conv_id: conversation_id, exchange_id: exchange_id, duration_ms: elapsed)
          else
            log.debug("action=complete_tick status=skipped reason=#{result[:reason]}",
                      conv_id: conversation_id, exchange_id: exchange_id, duration_ms: elapsed)
          end
          result
        end

        private

        def dream_agenda(profile:, goal:, **)
          return {} unless goal && goal[:status] == 'active'

          decision = profile.agenda.decide(task: goal[:domain])
          return {} unless decision.dig(:goal, :id) == goal[:id]

          preparation = Legion::Gaia::Mind::Preparation.build(goal: goal, decision: decision)
          task = goal[:domain].tr('_', ' ')
          focus = goal[:focus].tr('_', ' ')
          evidence = { open_goals: ["#{focus} during #{task} (#{goal[:kind].tr('_', ' ')})"],
                       questions: [preparation[:question]], next_checks: [preparation[:first_check]] }
          if decision[:method] && decision[:method_evidence_ids].any?
            approach = Legion::Gaia::Mind::Preparation::METHODS.fetch(decision[:method])
            evidence[:next_checks] = ["For #{focus}, #{approach}. #{preparation[:first_check]}"]
          end
          recent = profile.agenda.method_outcomes
          last = recent.reverse.find { |item| item[:task] == goal[:domain] && item[:focus] == goal[:focus] }
          if last
            method = Legion::Gaia::Mind::Preparation::METHODS.fetch(last[:method])
            result = last[:success] ? 'matched' : 'missed'
            evidence[:outcomes] = ["The last attempt to #{method} #{result} the observed outcome for #{focus}."]
          end
          evidence
        end

        def observed_turn(identity, signals, results)
          return unless results.is_a?(Hash) && signals.is_a?(Array) && signals.all?(Hash)
          return unless Legion::Gaia::Mind::Store.valid_id?(value: identity)
          return if results.values.any? { |phase| phase.is_a?(Hash) && phase[:reason] == :gaia_shutting_down }

          candidates = signals.select { |signal| signal[:source_type] == :human_direct && !signal[:signal_only] }
          return unless candidates.one?

          human = candidates.first
          turn = @turns.get[turn_key(identity, human[:conversation_id], human[:exchange_id])]
          return unless turn && same_exchange?(signals: signals, human: human, turn: turn, identity: identity)

          # A uniquely identified accepted message can share an exchange with
          # a tool or ambient signal. Group arousal is not personal evidence.
          [human, turn, signals.one? ? results : {}]
        end

        def same_exchange?(signals:, human:, turn:, identity:)
          scope = human.values_at(:conversation_id, :exchange_id)
          signals.all? do |signal|
            signal.values_at(:identity, :principal_id).compact.uniq == [identity] &&
              signal.values_at(:conversation_id, :exchange_id) == scope &&
              (!signal[:context_key] || signal[:context_key] == turn[:key])
          end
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

          sample = text[0, Legion::Settings[:gaia][:learning][:context][:observation_characters]].strip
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
