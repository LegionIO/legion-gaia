# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'securerandom'
require 'time'
require 'legion/extensions/agentic/language/dream_review'
require 'legion/extensions/agentic/homeostasis/settings'
require 'legion/gaia/mind/dream_requests'
require 'legion/gaia/mind/native_inquiry'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Language receives only a random handle. Rebuild the inputs locally
      # before inference and check them again before journal commit.
      module DreamJobs
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::DreamRequests
        include Legion::Gaia::Mind::NativeInquiry

        private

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

          capacity = Legion::Settings[:extensions][:agentic][:language][:narrator][:max_journal_size]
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
          reasoning = dream_review_enabled? && options[:understand_conversations] == true
          { dream: dream, operation: goal_wake&.dig(:id), offline: !Legion::Gaia::Mind::Reasoning.enabled?,
            disabled: options[:prepare_on_idle] != true || !private_capability?(capability: :learn),
            reason: reasoning && private_capability?(capability: :reason),
            pursue: options[:pursue_goals] == true && private_capability?(capability: :pursue) }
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

            run_native_inquiry(task: task, context: context, operation_id: operation_id)
            return unavailable_dream(task: task) unless current_dream_context(task: task)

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
          if narration.is_a?(Hash) && narration.values_at(:success, :status,
                                                          :reason) == [false, :skipped, :repeated_dream]
            return narration.slice(:success, :status, :reason)
          end
          return { success: false, status: :deferred } unless narration.is_a?(Hash) && narration[:success] == true

          result = { success: narration[:success], tick_number: task[:tick], results: { dream_narration: narration } }
          status = commit_dream(host: task[:host], context: context, result: result)
          { success: status == :reviewed, status: status || :deferred }
        end
      end
    end
  end
end
