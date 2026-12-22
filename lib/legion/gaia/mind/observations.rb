# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class Mind
      module Observations
        include Legion::Logging::Helper

        # Read the accepted model of this partnership again at dream time.
        # Corrections, holds and erasure supersede the original human turn.
        def dream_context(identity:, context_key:, **)
          state = @store.read(identity: identity)
          return unless state && state[:contexts].any? { |row| row[:key] == context_key }

          profile = Legion::Gaia::Mind::Experience.new(store: @store, state: state, key: context_key)
          partner = profile.partnership
          report = partner.report
          facts = report[:concepts].reject { |row| row[:forget_pending] }
          plan = profile.agenda.review
          evidence = dream_agenda(profile: profile, goal: plan[:selected])
          add_dream_observations!(facts: facts, report: report, evidence: evidence)
          preferences = profile.preferences.map { |domain, row| "#{domain} preference is #{row[:value]}" }
          evidence[:preferences] = preferences unless preferences.empty?
          return if evidence.empty?

          scope = @store.digest(parts: [partner.scope, state[:history_epoch], plan[:vetoes], preferences])
          { identity: identity, scope: scope, evidence: evidence }
        end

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

        def complete_tick(identity:, signals:, results:, conversation_id:, exchange_id:, idle_clock: nil, **)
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
            # Only an accepted, completed human turn can select a project. The
            # clock commits in the same transaction as its replay marker.
            state.delete(:idle_schedule)
            if idle_clock && !human[:private] && human[:context_key] == turn[:key]
              state[:idle_schedule] = { context_key: turn[:key], clock: idle_clock }
            end
            { recorded: true, observation_count: observed.dig(:identity, :observation_count),
              decision: decision.slice(:focus, :method, :reason, :status, :task) }
          end
        end

        def idle_schedule(identity:, **)
          state = @store.read(identity: identity)
          schedule = state&.dig(:idle_schedule)
          return unless schedule.is_a?(Hash) && state[:contexts].any? { |row| row[:key] == schedule[:context_key] }

          schedule.slice(:context_key, :clock)
        end

        def advance_idle_clock(identity:, context_key:, clock:, **)
          return unless clock

          @store.update(identity: identity) do |state, _|
            schedule = state[:idle_schedule]
            next { recorded: false } unless schedule.is_a?(Hash) && schedule[:context_key] == context_key

            prior = schedule[:clock]
            next { recorded: false } unless prior.is_a?(Hash) && prior[:last_signal_at] == clock[:last_signal_at]

            schedule[:clock] = clock
            { recorded: true }
          end
        end

        private

        def add_dream_observations!(facts:, report:, evidence:, **)
          return if facts.empty?

          # Memory returns newest first. Keep the source of the live goal in
          # view even if there is only space for one observation.
          pursuit = report[:selected_pursuit] || report[:pursuits].reverse.find do |goal|
            goal[:status] == 'ready' && goal[:verified] && !goal[:paused] && !goal[:forget_pending]
          end
          need = facts.find { |row| row[:id] == pursuit[:need_id] } if pursuit
          ordered = need ? [need] | facts : facts
          evidence[:observations] = ordered.map do |row|
            "#{row[:topic]} (#{row[:source]} #{row[:kind]}) #{row[:value]}"
          end
          add_dream_progress!(pursuit: pursuit, evidence: evidence) if need
        end

        def add_dream_progress!(pursuit:, evidence:, **)
          if pursuit[:status] == 'ready'
            evidence[:outcomes] ||= []
            evidence[:outcomes] << "Reviewed and awaiting feedback on #{pursuit[:objective]}"
          else
            evidence[:open_goals] ||= []
            evidence[:open_goals].unshift("#{pursuit[:objective]} (#{pursuit[:stage]})")
            checks = Array(pursuit[:criteria]) + Array(pursuit[:steps])
            evidence[:next_checks] = checks | Array(evidence[:next_checks]) if checks.any?
          end
        end

        def dream_agenda(profile:, goal:, **)
          return {} unless goal && goal[:status] == 'active'

          decision = profile.agenda.decide(task: goal[:domain])
          return {} unless decision.dig(:goal, :id) == goal[:id]

          preparation = Legion::Gaia::Mind::Preparation.build(goal: goal, decision: decision)
          task = goal[:domain].tr('_', ' ')
          focus = goal[:focus].tr('_', ' ')
          evidence = { open_goals: ["#{focus} during #{task} (#{goal[:kind].tr('_', ' ')})"],
                       questions: [preparation[:question]], next_checks: [preparation[:first_check]] }
          recent = profile.context[:outcomes].last(Legion::Settings[:gaia][:learning][:evidence][:max_outcomes])
          last = recent.reverse.find { |item| item[:task] == goal[:domain] && item[:focus] == goal[:focus] }
          if last
            method = Legion::Gaia::Mind::Preparation::METHODS.fetch(last[:method])
            result = last[:success] ? 'matched' : 'missed'
            evidence[:outcomes] = ["The last attempt to #{method} #{result} the observed outcome for #{focus}."]
          end
          evidence
        end

        def observed_turn(identity, signals, results)
          return unless results.is_a?(Hash) && signals.is_a?(Array) && signals.size == 1
          return unless Legion::Gaia::Mind::Store.valid_id?(value: identity)
          return if results.values.any? { |phase| phase.is_a?(Hash) && phase[:reason] == :gaia_shutting_down }

          human = signals.first
          return unless human.is_a?(Hash) && human[:source_type] == :human_direct && !human[:signal_only]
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
