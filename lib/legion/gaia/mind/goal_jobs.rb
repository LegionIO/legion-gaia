# frozen_string_literal: true

require 'securerandom'
require 'legion/extensions/agentic/executive/helpers/goal_routes'
require 'legion/extensions/agentic/homeostasis/core/helpers/regulator'
require 'legion/extensions/tick/helpers/heartbeat'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # The heartbeat lock owns one queued handoff. The existing pending
      # and work_due indexes remain authoritative across a process restart.
      module GoalJobs
        include Legion::Logging::Helper

        private

        def bind_goal_operations
          boot = @started_at
          Legion::Extensions::Agentic::Executive::Helpers::GoalRoutes.context = lambda do |**args, &operation|
            with_goal_context(**args, &operation) if @started_at.equal?(boot)
          end
          Legion::Extensions::Tick::Helpers::Heartbeat.operation = lambda do |&submit|
            next { error: :stale_heartbeat } unless @started_at.equal?(boot)

            heartbeat(schedule_dream: true, &submit)
          end
        end

        def unbind_goal_operations
          Legion::Extensions::Tick::Helpers::Heartbeat.operation = nil
          Legion::Extensions::Agentic::Executive::Helpers::GoalRoutes.context = nil
          @goal_wake = nil
          @goal_cursor = nil
        end

        def goal_job(result:, signals:)
          return if @goal_wake || !goal_access?

          prepare_only = Array(result[:phases_scheduled]).include?(:memory_audit) || work_policy_revision.nil?
          return unless @mind_store.work_due?(prepare_only: prepare_only)

          busy = occupied_owners(signals)
          regulator = Legion::Extensions::Agentic::Homeostasis::Core::Helpers::Regulator
          defer_preparation = regulator.defer_preparation?(tick_result: result)
          now = Time.now.to_i
          due_by = now unless prepare_only
          wake = @mind_store.prepare_next(due_by: due_by, exclude_owners: busy, after_owner: @goal_cursor) do |state|
            @goal_cursor = state.fetch(:owner)
            next unless work_owner?(owner: @goal_cursor)

            issue_goal(state, due_by, now, defer_preparation)
          end
          return unless wake

          args = { tick: @tick_count, started_at: @started_at.iso8601(9), prepare_only: prepare_only,
                   operation_id: wake.fetch(:id) }
          @goal_wake = wake.merge(job: args.freeze)
          args
        end

        def occupied_owners(signals = [])
          identifiers = signals.filter_map { |signal| signal[:identity] || signal[:principal_id] }
          (identifiers | @sensory_buffer.pending_identities).filter_map do |identity|
            @mind_store.owner_key(identity: identity) if Legion::Gaia::Mind::Store.valid_id?(value: identity)
          end
        end

        def issue_goal(state, due_by, now, defer_preparation)
          candidates = state[:contexts].filter_map do |context|
            kind = pending_kind(context, due_by, defer_preparation)
            [context, kind] if kind
          end
          context, kind = candidates.min_by { |row, _| row.dig(:goal_operation, :sequence).to_i }
          return unless context

          sequence = state[:contexts].map { |row| row.dig(:goal_operation, :sequence).to_i }.max + 1
          record = { id: SecureRandom.hex(32).freeze, kind: kind, status: 'queued', at: now, sequence: sequence }
          context[:goal_operation] = record
          state.slice(:owner, :generation).merge(key: context.fetch(:key), id: record[:id], kind: kind,
                                                 revision: goal_revision(state, context))
        end

        def goal_revision(state, context)
          evidence = context.slice(:pending, :pending_release_check, :agenda, :pursuit, :work_due, :work_epoch,
                                   :knowledge, :preferences, :pending_removals, :suspended_removals, :reference_epoch)
          @mind_store.digest(parts: [state[:history_epoch], evidence])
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
          wake = @goal_wake
          return unless wake && !wake[:admitted] && wake[:job] == job
          return release_goal_job(job, 'stale') unless goal_ready?(wake)

          accepted = update_goal_job(wake, 'running', task_id)
          return release_goal_job(job, 'stale') unless accepted

          wake[:admitted] = true
          wake
        end

        def goal_ready?(wake)
          goal_access? && work_owner?(owner: wake[:owner]) && !occupied_owners.include?(wake[:owner])
        end

        def goal_access?
          started? && !shutting_down? && @persistence_ready && @mind_store&.current? && mind &&
            Legion::Settings[:gaia][:learning][:prepare_on_idle] == true &&
            private_capability?(capability: :read) && private_capability?(capability: :learn) &&
            private_capability?(capability: :pursue) && Legion::Gaia::BondRegistry.lifecycle_ready?
        end

        def release_goal_job(job, status)
          Legion::Gaia::TrackerPersistence.write_lock.synchronize do
            wake = @goal_wake
            next unless wake && wake[:job] == job
            next if status == 'rejected' && wake[:admitted]

            @goal_wake = nil
            update_goal_job(wake, status) if goal_access? && work_owner?(owner: wake[:owner])
          end
          nil
        end

        def update_goal_job(wake, status, task_id = nil)
          @mind_store.finish_work(**wake.slice(:owner, :generation)) do |state|
            row = state[:contexts].find { |item| item[:key] == wake[:key] }
            current = row&.dig(:goal_operation)
            next unless current && current[:id] == wake[:id] && %w[queued running].include?(current[:status])

            if (status == 'running') && !(current[:status] == 'queued' && goal_revision(state, row) == wake[:revision])
              next
            end

            current[:task_id] = task_id if task_id.is_a?(Integer) && task_id.positive?
            current.merge!(status: status, at: Time.now.to_i)
            true
          end
        end
      end
    end
  end
end
