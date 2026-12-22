# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'securerandom'
require 'time'
require 'legion/extensions/tick/helpers/heartbeat'
require 'legion/extensions/tick/helpers/timing'
require 'legion/extensions/agentic/language/dream_review'
require 'legion/extensions/agentic/homeostasis/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Language receives only a random handle. Rebuild the inputs locally
      # before inference and check them again before journal commit.
      module DreamJobs
        include Legion::Logging::Helper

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

          scope = { identity: identity, context_key: context_key }
          @registry.restore_idle_context!(clock: clock, **scope)
          host = @registry.tick_host_for(**scope)
          return { reason: :stale_dream } unless host && host.idle_clock == clock

          target = host.idle_transition
          return requested_tick(scope: scope, target: target) if target[:due] && target[:mode] == :dormant_active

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

        def bind_dream_operations
          @dream_operations = Concurrent::AtomicReference.new({}.freeze)
          @dream_handler = method(:with_dream_context)
          Legion::Extensions::Agentic::Language.bind_dream_review!(handler: @dream_handler)
        end

        def unbind_dream_operations
          Legion::Extensions::Agentic::Language.unbind_dream_review!(handler: @dream_handler)
          @dream_handler = nil
          @dream_operations = nil
        end

        def schedule_dream!(dream:, **)
          dream[:defer] = ->(selection:) { dream[:selection] = selection }
        end

        def dream_review_enabled?
          return false unless Legion::Settings[:extensions][:tick][:enabled] == true

          capacity = Legion::Extensions::Agentic::Language.settings[:narrator][:max_journal_size]
          capacity.is_a?(Integer) && capacity.positive?
        end

        def activity_runtime(identity:, context_key:, **)
          tasks = @dream_operations&.get || {}
          task = tasks.each_value.find do |item|
            item[:identity] == identity && item[:context_key] == context_key &&
              item[:deadline] > ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          end
          options = Legion::Settings[:gaia][:learning]
          dream = task[:running] ? :running : :queued if task
          reasoning = dream_review_enabled? && options[:understand_conversations]
          { dream: dream, operation: goal_wake&.dig(:id), offline: !Legion::Gaia::Mind::Reasoning.enabled?,
            disabled: !options[:prepare_on_idle] || !private_capability?(capability: :learn),
            reason: reasoning && private_capability?(capability: :reason),
            pursue: options[:pursue_goals] && private_capability?(capability: :pursue) }
        end

        def dream_in_flight?(identity:, context_key:, **)
          now = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          @dream_operations.get.any? do |_, task|
            task[:identity] == identity && task[:context_key] == context_key &&
              (task[:running] || task[:deadline] > now)
          end
        end

        def reserve_dream(host:, context:, result:, **)
          dream = context.fetch(:dream)
          return unless dream[:selection] && host.awaiting_dream?(tick_number: result[:tick_number])

          lease = Legion::Settings[:extensions][:agentic][:homeostasis][:idle_budget][:lease_seconds]
          return unless lease.is_a?(Integer) && lease.positive?

          now = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          revision = @mind_store.digest(parts: dream.except(:defer, :selection))
          reservation = context.slice(:identity, :context_key).merge(
            boot: @started_at, host: host, tick: result[:tick_number], deadline: now + lease,
            revision: revision, selection: dream[:selection]
          ).freeze
          publish_dream(reservation: reservation, now: now)
        end

        # Publication may retry. Keep all host calls and side effects outside it.
        def publish_dream(reservation:, now:)
          capacity = Legion::Settings[:gaia][:tick][:signal_capacity]
          id = SecureRandom.hex(32).freeze
          scope = reservation.slice(:identity, :context_key)
          published = @dream_operations.update do |tasks|
            live = tasks.reject { |_, task| !task[:running] && task[:deadline] <= now }
            occupied = live.any? { |_, task| task.slice(:identity, :context_key) == scope }
            next live.freeze if live.size >= capacity || occupied

            live.merge(id => reservation).freeze
          end
          return id if published[id].equal?(reservation)

          reason = published.size >= capacity ? :capacity : :in_flight
          log.debug { "[gaia] action=reserve_dream status=deferred tick=#{reservation[:tick]} reason=#{reason}" }
          nil
        end

        def dream_job(result:, **)
          id = result[:dream_operation_id]
          { kind: :dream, operation_id: id } if id && @dream_operations.get.key?(id)
        end

        def discard_dream(operation_id:, claim: nil, **)
          @dream_operations&.update do |tasks|
            task = tasks[operation_id]
            next tasks unless task && (claim ? task.equal?(claim) : !task[:running])

            tasks.except(operation_id).freeze
          end
          nil
        end

        def with_dream_context(operation_id:, **)
          with_active_operation(fallback: { success: false, status: :inactive }) do
            task = claim_dream(operation_id: operation_id)
            return { success: false, status: :stale } unless task

            context = current_dream_context(task: task)
            return unavailable_dream(task: task) unless context

            narrator = @registry.phase_handlers_for(identity: task[:identity])[:dream_narration]
            return { success: false, status: :deferred } unless narrator

            commit = ->(narration:) { finish_dream(task: task, context: context, narration: narration) }
            yield narrator: narrator, context: context, selection: task[:selection], commit: commit
          ensure
            discard_dream(operation_id: operation_id, claim: task) if task
          end
        end

        def claim_dream(operation_id:)
          operations = @dream_operations
          task = operations&.get&.fetch(operation_id, nil)
          return unless task && !task[:running]

          claim = task.merge(running: true).freeze
          published = operations.update do |tasks|
            tasks[operation_id].equal?(task) ? tasks.merge(operation_id => claim).freeze : tasks
          end
          claim if published[operation_id].equal?(claim)
        end

        def unavailable_dream(task:)
          expired = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) >= task[:deadline]
          { success: false, status: expired ? :expired : :stale }
        end

        def current_dream_context(task:)
          return unless task[:boot].equal?(@started_at) && !shutting_down? && @mind_store.current?
          return unless dream_review_enabled?
          return if ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) >= task[:deadline]
          return if @sensory_buffer.pending_identities.include?(task[:identity])

          scope = task.slice(:identity, :context_key)
          host = @registry.tick_host_for(**scope)
          return unless host.equal?(task[:host]) && host.awaiting_dream?(tick_number: task[:tick])

          dream = idle_dream(**scope)
          return unless dream && @mind_store.digest(parts: dream) == task[:revision]

          scope.merge(dream: dream, conversation_id: nil, exchange_id: nil, partner_observations: [])
        end

        def finish_dream(task:, context:, narration:)
          return unavailable_dream(task: task) unless current_dream_context(task: task)
          return { success: false, status: :deferred } unless narration.is_a?(Hash) && narration[:success] == true

          result = { success: narration[:success], tick_number: task[:tick], results: { dream_narration: narration } }
          status = commit_dream(host: task[:host], context: context, result: result)
          { success: status == :reviewed, status: status || :deferred }
        end
      end
    end
  end
end
