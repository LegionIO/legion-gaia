# frozen_string_literal: true

require 'legion/extensions/tick/helpers/heartbeat'
require 'legion/extensions/tick/helpers/timing'
require 'legion/logging/helper'
require 'legion/settings'

module Legion
  module Gaia
    class Mind
      # Owner requests share the same scope, policy and schedule as idle reviews.
      module DreamRequests
        include Legion::Logging::Helper

        def dream_history(identity:, project: nil, **)
          with_mind(identity, { available: false }) do |active|
            learning = Legion::Settings[:gaia][:learning]
            pursue = learning[:pursue_goals] == true && private_capability?(capability: :pursue)
            active.dream_history(identity: identity, project: project, pursue: pursue)
          end
        end

        # A request may select its own due project. It cannot advance a mode,
        # drain a queue, substitute a principal or choose the job destination.
        def request_dream_review(identity:, project: nil, **)
          result = with_active_operation(fallback: dream_request_result(reason: :not_started)) do
            next dream_request_result(reason: :router_only) if router_mode?

            Legion::Gaia::Settings.validate!(values: Legion::Settings[:gaia])
            source = @scheduled_heartbeat
            attempt = with_tick_admission { request_idle_tick(identity: identity, project: project, operation: source) }
            next dream_request_result(reason: :in_flight) unless attempt

            job = attempt[:job]
            next dream_request_result(**attempt) unless job

            release = -> { discard_job(job) }
            submission = Legion::Extensions::Tick::Helpers::Heartbeat.submit_work(
              operation: source, release: release, principal: attempt[:principal], **job
            )
            queued = submission[:success] == true && submission[:status] == :queued
            reason = queued ? :queued : :rejected
            dream_request_result(reason: reason, requested: queued, next_due_at: attempt[:next_due_at])
          end
          log.debug { "[gaia] action=request_dream_review status=#{result[:status]} reason=#{result[:reason]}" }
          result
        end

        private

        def dream_request_result(reason:, requested: false, next_due_at: nil, **)
          reason = :in_flight if !requested && %i[queued narrating].include?(reason)
          waiting = %i[no_signal idle_threshold backoff transition_pending pending_input in_flight
                       unchanged_evidence no_dream_content]
          status = waiting.include?(reason) ? :not_due : :unavailable
          { requested: requested, status: requested ? :queued : status, reason: reason, next_due_at: next_due_at }
        end

        def request_idle_tick(identity:, project:, operation:)
          tick = with_mind(identity, {}, :learn) do |active|
            schedule = active.requested_dream_schedule(identity: identity, project: project,
                                                       runtime: method(:activity_runtime))
            next { reason: :pending_input } if schedule[:reason] == :idle_threshold && !@sensory_buffer.empty?
            next schedule unless schedule[:reason] == :due

            prepare_requested_tick(identity: identity, operation: operation, **schedule)
          end
          return tick unless tick[:host]

          principal = scheduled_principal
          job = nil
          result = run_heartbeat(**tick) { |report, _signals| job = dream_job(result: report) }
          due = Legion::Extensions::Tick::Helpers::Timing.next_dream_at(
            clock: tick[:host].idle_clock, timing: Legion::Settings[:extensions][:tick]
          )
          return { job: job, principal: principal, next_due_at: due&.iso8601(6) } if job

          reason = result[:reason] == :stale_dream ? :stale_dream : :deferred
          reason = :budget_exhausted if Array(result[:phases_skipped]).include?(:dream_narration)
          { reason: reason, next_due_at: due&.iso8601(6) }
        end

        def prepare_requested_tick(identity:, context_key:, clock:, operation:, next_due_at:, **)
          return { reason: :pending_input } unless @sensory_buffer.empty?
          return { reason: :in_flight } if dream_in_flight?(identity: identity, context_key: context_key)
          return { reason: :contained } unless understand?

          return { reason: :disabled } unless dream_review_enabled?

          scheduler = Legion::Extensions::Tick::Helpers::Heartbeat
          return { reason: :scheduler_unavailable } unless scheduler.ready_for_dream?(operation: operation)

          @registry.restore_idle_context!(clock:, identity:, context_key:)
          host = @registry.tick_host_for(identity:, context_key:)
          return { reason: :stale_dream } unless host && host.idle_clock == clock

          target = host.idle_transition
          if target[:due] && target[:mode] == :dormant_active
            return requested_tick(scope: { identity:, context_key: }, target:)
          end

          { reason: :transition_pending, next_due_at: next_due_at }
        end

        def requested_tick(scope:, target:)
          context = idle_context_for(idle: scope.merge(mode: target[:mode]))
          return { reason: :stale_dream } unless context

          dream = context[:dream]
          return { reason: :no_dream_content } unless dream
          return { reason: :unchanged_evidence } if dream[:unchanged]

          schedule_dream!(dream: dream)
          tick = scheduled_tick(context: context, signals: [])
          tick[:error] ? { reason: tick[:error] } : tick
        end
      end
    end
  end
end
