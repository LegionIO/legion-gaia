# frozen_string_literal: true

require 'securerandom'
require 'legion/extensions/agentic/executive/goal_management/helpers/goal_validation'
require 'legion/extensions/agentic/executive/helpers/goal_routes'
require 'legion/extensions/agentic/executive/settings'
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

        def self.revision(store:, state:, context:, **)
          evidence = context.slice(:pending, :pending_release_check, :agenda, :pursuit, :work_due, :work_epoch,
                                   :knowledge, :preferences, :pending_removals, :suspended_removals, :reference_epoch)
          store.digest(parts: [state[:history_epoch], evidence])
        end

        def self.retry_at(store:, state:, context:, now:, **)
          rejected = context[:goal_retry_revision]
          return unless rejected && context.dig(:goal_operation, :status) == 'rejected'
          return unless rejected == revision(store: store, state: state, context: context)

          policy = Legion::Extensions::Agentic::Executive.settings[:goal_management]
          Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::GoalValidation.validate!(values: policy)
          due = context[:goal_operation][:at] + policy[:retry_seconds]
          due if due > now
        end

        private

        def bind_goal_operations
          boot = @started_at
          Legion::Extensions::Agentic::Executive::Helpers::GoalRoutes.context = lambda do |**args, &operation|
            with_goal_context(**args, &operation) if @started_at.equal?(boot)
          end
          @scheduled_heartbeat = lambda do |&submit|
            next { error: :stale_heartbeat } unless @started_at.equal?(boot)
            next heartbeat(schedule_dream: true) unless submit

            heartbeat(schedule_dream: true) do |**job, &release|
              worker = scheduled_principal
              delivery = worker ? job.merge(principal: worker) : job
              next submit.call(**delivery, &release) if job[:kind] == :dream

              receipt = submit.call(**delivery) { settle_handoff(job: job, released_at: Time.now.to_i) }
              queued = receipt.is_a?(Hash) && receipt[:success] == true && receipt[:status] == :queued
              settle_handoff(job: job, queued: queued)
              receipt
            end
          end
          Legion::Extensions::Tick::Helpers::Heartbeat.operation = @scheduled_heartbeat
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
          Legion::Gaia::TrackerPersistence.write_lock.synchronize do
            wake = @goal_wake
            next unless wake && !wake[:admitted] && wake[:job] == job

            wake[:submitted] = queued unless queued.nil?
            wake[:released_at] ||= released_at if released_at
            release_goal_job(job, 'rejected') if wake.key?(:submitted) && wake[:released_at]
          end
        end

        def unbind_goal_operations
          Legion::Extensions::Tick::Helpers::Heartbeat.operation = nil
          @scheduled_heartbeat = nil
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
          state.slice(:owner, :generation).merge(key: context.fetch(:key), id: record[:id], kind: kind,
                                                 revision: revision)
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
          return unless wake && !wake[:admitted] && !wake[:released_at] && wake[:job] == job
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

        def current_goal_job?(operation:, wake:, **)
          operation && operation[:id] == wake[:id] && %w[queued running].include?(operation[:status])
        end

        def update_goal_job(wake, status, task_id = nil)
          @mind_store.finish_work(**wake.slice(:owner, :generation)) do |state|
            row = state[:contexts].find { |item| item[:key] == wake[:key] }
            current = row&.dig(:goal_operation)
            next unless current_goal_job?(operation: current, wake: wake)

            if status == 'running'
              revision = Legion::Gaia::Mind::GoalJobs.revision(store: @mind_store, state: state, context: row)
              next unless current[:status] == 'queued' && revision == wake[:revision]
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
