# frozen_string_literal: true

require 'time'
require 'legion/extensions/agentic/executive/settings'
require 'legion/extensions/agentic/language/partner_signals'
require 'legion/extensions/agentic/memory/settings'
require 'legion/extensions/tick/helpers/timing'
require 'legion/gaia/mind/goal_jobs'
require 'legion/gaia/mind/preparation'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Read one current project without advancing Tick or claiming work.
      # A screened learning question remains separate from tasks and facts.
      module Activity
        include Legion::Logging::Helper

        private

        def activity_for(identity:, state:, profile:, report:, runtime:, selection_wait: nil, **)
          context = profile.context
          key = context[:key]
          live = runtime ? runtime.call(identity: identity, context_key: key) : {}
          schedule = scheduled_projects(state: state).find { |row| row[:context_key] == key }
          held = review_held?(context: context)
          live[:held] = true if held
          if schedule && !held && live[:reason] && (context[:dream_reviews] || schedule[:settled])
            view = dream_context(identity: identity, context_key: key, pursue: live[:pursue])
          end
          learning = profile.partnership.learning_goal(report: report) unless held || live[:disabled]
          {
            dream: dream_activity(context: context, schedule: schedule, view: view, live: live),
            work: work_activity(context:, state:, report:, live:, selection_wait:),
            learning_goal: learning
          }.compact
        end

        def dream_activity(context:, schedule:, view:, live:)
          events = view ? review_history(context: context, scope: view[:scope]) : []
          counts = events.flat_map { |row| row[:fingerprints].keys }.tally
          data = { reviews: events.size, evidence_counts: counts, last_attempt_at: nil, last_outcome: nil,
                   next_due_at: nil, status: :inactive, reason: :no_signal }
          return data unless schedule

          clock = schedule.fetch(:clock)
          timing = Legion::Settings[:extensions][:tick]
          due = Legion::Extensions::Tick::Helpers::Timing.next_dream_at(clock: clock, timing: timing)
          return data.merge(reason: :disabled) unless due

          completed, deferred = clock.values_at(:last_dream_completed_at, :last_dream_deferred_at)
          attempted = [completed, deferred].compact.max
          if attempted
            data[:last_attempt_at] = Time.at(0, attempted, :microsecond).utc.iso8601(6)
            data[:last_outcome] = attempted == deferred ? :deferred : events.last&.fetch(:disposition)&.to_sym
          end
          state, reason = dream_wait(live: live, clock: clock, due: due, view: view, attempted: attempted,
                                     timing: timing)
          data.merge(status: state, reason: reason, next_due_at: due.iso8601(6))
        end

        def dream_wait(live:, clock:, due:, view:, attempted:, timing:)
          return %i[waiting confirmation_required] if live[:held]
          return %i[inactive disabled] if live[:disabled] || live[:reason] == false
          return %i[running narrating] if live[:dream] == :running
          return %i[waiting queued] if live[:dream] == :queued
          return %i[waiting unchanged_evidence] if view&.dig(:unchanged)

          if due > Time.now.utc
            return %i[waiting backoff] if attempted && attempted >= clock[:last_signal_at]

            return %i[waiting idle_threshold]
          end
          if Legion::Extensions::Tick::Helpers::Timing.dream_transition_pending?(clock: clock, timing: timing)
            return %i[waiting transition_pending]
          end
          return %i[waiting provider_unavailable] if live[:offline]

          %i[eligible due]
        end

        def work_activity(context:, state:, report:, live:, selection_wait:)
          operation = context[:goal_operation]
          retry_at = Legion::Gaia::Mind::GoalJobs.retry_at(store: @store, state: state, context: context,
                                                           now: Time.now.to_i)
          status, reason = work_wait(context:, operation:, live:, retry_at:, report:, selection_wait:)
          active = (report[:goals] + report[:pursuits]).count do |goal|
            goal[:status] == 'active' && !goal[:paused] && !goal[:forget_pending]
          end
          pending = state.fetch(:pending_ticks, []).count do |row|
            row[:stage] == 'sampled' && row[:context_key] == context[:key]
          end
          pending += 1 if context[:pending_release_check]
          due = retry_at || context[:work_due]
          outcome = operation&.fetch(:status)
          {
            status: status, reason: reason, active_goals: active, pending_measurements: pending,
            **selected_work(report: report, live: live),
            last_attempt_at: operation && Time.at(operation[:at]).utc.iso8601(6),
            last_outcome: %w[queued running].include?(outcome) ? nil : outcome&.to_sym,
            next_due_at: due&.positive? ? Time.at(due).utc.iso8601(6) : nil
          }
        end

        def selected_work(report:, live:)
          return {} if live[:held] || live[:disabled] || live[:pursue] == false

          goal = report[:selected_goal]
          return {} unless goal && goal[:status] == 'active' && !goal[:paused] && !goal[:forget_pending]

          decision = report[:decision]
          return {} unless decision && decision[:status] == :chosen && decision[:focus] == goal[:focus]
          return {} unless Legion::Extensions::Agentic::Language::PartnerSignals::FOCI.key?(decision[:focus])

          fields = decision.slice(:focus)
          fields[:method] = decision[:method] if Legion::Gaia::Mind::Preparation::METHODS.key?(decision[:method])
          fields
        end

        def work_wait(context:, operation:, live:, retry_at:, report:, selection_wait:)
          return %i[waiting confirmation_required] if live[:held]
          return %i[inactive disabled] if live[:disabled] || live[:pursue] == false

          if operation && operation[:id] == live[:operation]
            return %i[running in_progress] if operation[:status] == 'running'
            return %i[waiting queued] if operation[:status] == 'queued'
          end
          return %i[waiting backoff] if retry_at

          return %i[eligible release_check] if context[:pending_release_check]
          return %i[eligible preparation] if context[:pending]
          return unselected_work(report:, selection_wait:) unless context[:work_due]
          return %i[waiting backoff] if context[:work_due] > Time.now.to_i
          return %i[waiting provider_unavailable] if live[:offline]

          %i[eligible due]
        end

        # Executive reports a full queue only if another eligible need is
        # waiting. Memory identifies conflicting values before a need can
        # reach Executive. Only report a conflict that could hold up work.
        def unselected_work(report:, selection_wait:)
          return %i[waiting ready_queue_full] if selection_wait == :ready_queue_full

          candidates = report.fetch(:hypotheses)
          return %i[inactive no_work] if candidates.empty?

          memory = Legion::Settings[:extensions][:agentic][:memory][:partner_knowledge]
          goals = Legion::Settings[:extensions][:agentic][:executive][:goal_management]
          minimum = [memory[:direct_threshold], goals[:min_explicit_confidence]].max
          conflict = candidates.any? do |row|
            row[:kind] == 'need' && row[:reason] == 'conflicting_values' && row[:source] == 'explicit' &&
              row[:confidence] >= minimum && !row[:paused] && !row[:forget_pending]
          end
          conflict ? %i[waiting conflicting_needs] : %i[inactive no_work]
        end
      end
    end
  end
end
