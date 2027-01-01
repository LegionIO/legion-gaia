# frozen_string_literal: true

require 'securerandom'
require 'concurrent/atomic/atomic_reference'
require 'legion/extensions/agentic/executive/goal_management/helpers/goal_validation'
require 'legion/extensions/agentic/executive/helpers/goal_routes'
require 'legion/extensions/agentic/executive/settings'
require 'legion/extensions/agentic/homeostasis/core/helpers/regulator'
require 'legion/extensions/tick/helpers/heartbeat'
require 'legion/gaia/mind/partnership'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Each boot owns one local handoff. The pending and work_due indexes
      # remain authoritative across a process restart.
      module GoalJobs
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        def self.revision(store:, state:, context:, **)
          evidence = context.slice(:pending, :pending_release_check, :agenda, :pursuit, :work_due, :work_epoch,
                                   :knowledge, :preferences, :pending_removals, :suspended_removals, :reference_epoch)
          store.digest(parts: [state[:history_epoch], evidence])
        end

        def self.retry_at(store:, state:, context:, now:, **)
          rejected = context[:goal_retry_revision]
          return unless rejected && context.dig(:goal_operation, :status) == 'rejected'
          return unless rejected == revision(store: store, state: state, context: context)

          policy = Legion::Settings[:extensions][:agentic][:executive][:goal_management]
          Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::GoalValidation.validate!(values: policy)
          due = context[:goal_operation][:at] + policy[:retry_seconds]
          due if due > now
        end

        private

        def bind_goal_operations(research: nil, **)
          boot = @started_at
          @goal_slot = Concurrent::AtomicReference.new
          @goal_context = lambda do |**args, &operation|
            with_goal_context(**args, research: research, &operation) if @started_at.equal?(boot)
          end
          Legion::Extensions::Agentic::Executive::Helpers::GoalRoutes.context = @goal_context
          @scheduled_heartbeat = lambda do |&submit|
            next { error: :stale_heartbeat } unless @started_at.equal?(boot)
            next heartbeat(schedule_dream: true) unless submit

            heartbeat(schedule_dream: true) do |**job, &release|
              worker = scheduled_principal
              delivery = worker ? job.merge(principal: worker) : job
              next submit.call(**delivery, &release) if job[:kind] == :dream

              receipt = submit.call(**delivery) { settle_handoff(job: job, released_at: Time.now.to_i) }
              queued = receipt.is_a?(Hash) && receipt[:success] == true && receipt[:status] == :queued
              settle_handoff(job:, queued:)
              receipt
            end
          end
          Legion::Extensions::Tick::Helpers::Heartbeat.bind!(operation: @scheduled_heartbeat)
        end

        # The optional host RBAC service resolves roles from its assignments.
        # This is the running installation, never the person who supplied input.
        def scheduled_principal(**)
          return unless defined?(Legion::Rbac::Principal)

          Legion::Rbac::Principal.new(id: @agent_id, type: :worker)
        end

        # A fast worker can finish before Dispatch returns. Only a confirmed
        # queue admission followed by no Runner admission warrants a delay.
        def settle_handoff(job:, queued: nil, released_at: nil, **)
          wake = @goal_slot&.update do |current|
            next current unless current && current[:job] == job && !current[:admitted] && !current[:closing]

            if released_at
              current.merge(released_at: current[:released_at] || released_at).freeze
            else
              current.merge(submitted: queued).freeze
            end
          end
          release_goal_job(job, 'rejected') if wake && wake[:job] == job && wake.key?(:submitted) && wake[:released_at]
        end

        def goal_wake = @goal_slot&.get

        def unbind_goal_operations
          Legion::Extensions::Tick::Helpers::Heartbeat.unbind!(operation: @scheduled_heartbeat)
          Legion::Extensions::Agentic::Executive::Helpers::GoalRoutes.unbind!(context: @goal_context)
          @scheduled_heartbeat = @goal_context = nil
          @goal_slot = @goal_cursor = nil
        end

        def goal_job(result:, signals:)
          slot = @goal_slot
          tick = { tick: @tick_count, started_at: @started_at.iso8601(9).freeze }.freeze
          return unless slot&.compare_and_set(nil, tick) && goal_access?

          # Probe the authorized queues before checking the model policy.
          # An audit can only prepare pending work, even with reasoning enabled.
          audit = Array(result[:phases_scheduled]).include?(:memory_audit)
          return unless @mind_store.work_due?(prepare_only: audit)

          now = Time.now.to_i
          due_by = now unless audit || work_policy_revision.nil?
          busy = occupied_owners(signals)
          regulator = Legion::Extensions::Agentic::Homeostasis::Core::Helpers::Regulator
          defer_preparation = regulator.defer_preparation?(tick_result: result)
          wake = @mind_store.prepare_next(due_by: due_by, exclude_owners: busy, after_owner: @goal_cursor) do |state|
            @goal_cursor = state.fetch(:owner)
            next unless goal_access? && work_owner?(owner: @goal_cursor)

            issue_goal(state, due_by, now, defer_preparation)
          end
          return unless wake

          args = tick.merge(prepare_only: due_by.nil?, operation_id: wake.fetch(:id)).freeze
          return unless slot.compare_and_set(tick, wake.merge(job: args).freeze)

          log.debug { "[gaia] action=reserve_goal tick=#{tick[:tick]} kind=#{wake[:kind]} operation_id=#{wake[:id]}" }
          args
        ensure
          # A deferred or interrupted selection must leave the next tick free.
          slot&.compare_and_set(tick, nil) if tick
        end

        def occupied_owners(signals = [])
          identifiers = signals.filter_map { |signal| signal[:identity] || signal[:principal_id] }
          (identifiers | @sensory_buffer.pending_identities).filter_map do |identity|
            @mind_store.owner_key(identity: identity) if Legion::Gaia::Mind::Store.valid_id?(value: identity)
          end
        end

        def issue_goal(state, due_by, now, defer_preparation)
          candidates = state[:contexts].filter_map do |context|
            next if Legion::Gaia::Mind::GoalJobs.retry_at(store: @mind_store, state: state, context: context, now: now)

            kind = pending_kind(context, due_by, defer_preparation)
            [context, kind] if kind
          end
          context, kind = candidates.min_by { |row, _| row.dig(:goal_operation, :sequence).to_i }
          return unless context

          sequence = state[:contexts].map { |row| row.dig(:goal_operation, :sequence).to_i }.max + 1
          record = { id: SecureRandom.hex(32).freeze, kind: kind, status: 'queued', at: now, sequence: sequence }
          context.delete(:goal_retry_revision)
          context[:goal_operation] = record
          revision = Legion::Gaia::Mind::GoalJobs.revision(store: @mind_store, state: state, context: context)
          partner = Legion::Gaia::Mind::Partnership.new(store: @mind_store, state:, context:) if kind == 'initiative'
          state.slice(:owner, :generation).merge(key: context.fetch(:key), id: record[:id], kind:, revision:,
                                                 reference_scope: partner&.reference_scope)
        end

        def pending_kind(context, due_by, defer_preparation)
          if context[:pending_release_check]
            return 'check' if Legion::Settings[:gaia][:learning][:pursue_goals] == true

            return
          end

          due = due_by && context[:work_due] && context[:work_due] <= due_by
          if !defer_preparation && context[:pending] && (!due || context.dig(:goal_operation, :kind) != 'preparation')
            return 'preparation'
          end

          'initiative' if due
        end

        def discard_job(job)
          return discard_dream(operation_id: job.fetch(:operation_id)) if job[:kind] == :dream

          release_goal_job(job, 'rejected')
        end

        def admit_goal_job(job, task_id)
          slot = @goal_slot
          admission = Object.new
          wake = slot&.update do |current|
            next current unless current && current[:job] == job
            next current if current[:admitted] || current[:released_at] || current[:closing]

            current.merge(admitted: admission).freeze
          end
          return unless wake && wake[:admitted].equal?(admission)

          begin
            accepted = goal_ready?(wake) && update_goal_job(wake, 'running', task_id)
            return wake if accepted

            release_goal_job(job, 'stale')
          ensure
            slot.compare_and_set(wake, nil) unless accepted
          end
        end

        # The store reopens the exact project inside its writer transaction.
        # A correction can arrive after admission but before this second read.
        def goal_operation(wake)
          eligible = lambda do |state:, context:|
            goal_ready?(wake) && current_goal_evidence?(wake, state, context)
          end
          wake.slice(:owner, :generation, :id, :kind, :key, :reference_scope).merge(eligible: eligible).freeze
        end

        def current_goal_evidence?(wake, state, context)
          wake[:revision] == Legion::Gaia::Mind::GoalJobs.revision(store: @mind_store, state: state, context: context)
        end

        def goal_ready?(wake)
          current_goal_wake?(wake) && !occupied_owners.include?(wake[:owner])
        end

        # An idle owner is needed to start work. Once leased, the store
        # checks the exact operation, step and request against the live state.
        def current_goal_wake?(wake)
          goal_wake.equal?(wake) && goal_access? && work_owner?(owner: wake[:owner])
        end

        def goal_access?
          started? && !shutting_down? && @persistence_ready && learning_active? &&
            Legion::Settings[:gaia][:learning][:prepare_on_idle] == true &&
            private_capability?(capability: :learn, additional: [:pursue]) && Legion::Gaia::BondRegistry.lifecycle_ready?
        end

        def release_goal_job(job, status)
          slot = @goal_slot
          closing = Object.new
          wake = slot&.update do |current|
            next current unless current && current[:job] == job && !current[:closing]
            next current if status == 'rejected' && current[:admitted]

            current.merge(closing: closing).freeze
          end
          return unless wake && wake[:closing].equal?(closing)

          begin
            saved = update_goal_job(wake, status) if goal_access? && work_owner?(owner: wake[:owner])
            if saved && status == 'rejected'
              log.warn do
                "[gaia] action=goal status=rejected operation_id=#{wake[:id]} queued=#{wake[:submitted] == true}"
              end
            end
          ensure
            slot.compare_and_set(wake, nil)
          end
          nil
        end

        def current_goal_job?(operation:, wake:, **)
          operation && operation[:id] == wake[:id] && %w[queued running].include?(operation[:status])
        end

        def update_goal_job(wake, status, task_id = nil)
          @mind_store.finish_work(**wake.slice(:owner, :generation)) do |state|
            row = state[:contexts].find { |item| item[:key] == wake[:key] }
            current = row&.dig(:goal_operation)
            next unless current_goal_job?(operation: current, wake: wake)

            if status == 'running'
              next unless current[:status] == 'queued' && current_goal_evidence?(wake, state, row) && goal_ready?(wake)
            elsif status == 'rejected' && wake[:submitted] && wake[:released_at]
              row[:goal_retry_revision] = wake.fetch(:revision)
            end

            current[:task_id] = task_id if task_id.is_a?(Integer) && task_id.positive?
            current.merge!(status: status, at: wake[:released_at] || Time.now.to_i)
            true
          end
        end
      end
    end
  end
end
