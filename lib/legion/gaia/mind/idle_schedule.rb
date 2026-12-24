# frozen_string_literal: true

require 'legion/extensions/tick/helpers/state'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # The latest clock retains the original version-one shape. Earlier
      # projects carry their own signal times and journal backoff.
      module IdleSchedule
        include Legion::Logging::Helper

        def idle_schedule(identity:, **)
          idle_schedules(identity: identity).last
        end

        def idle_schedules(identity:, **)
          scheduled_projects(state: @store.read(identity: identity)).map { |row| row.slice(:context_key, :clock) }
        end

        # Inspect exactly one owner's saved clock. Never fall back to the
        # last active project or create a new context on a manual request.
        def requested_dream_schedule(identity:, project:, runtime:, **)
          unless valid_project?(project)
            log.debug { '[gaia] action=dream_schedule status=skipped reason=invalid_project' }
            return { reason: :invalid_project }
          end

          key = project ? @store.digest(parts: ['project', project]) : Legion::Gaia::Mind::Experience::GLOBAL
          state = @store.read(identity: identity)
          row = scheduled_projects(state: state).find { |item| item[:context_key] == key }
          unless row
            log.debug { "[gaia] action=dream_schedule scope=#{key} status=skipped reason=no_signal" }
            return { reason: :no_signal }
          end

          context = state[:contexts].find { |item| item[:key] == key }
          if review_held?(context: context)
            log.debug { "[gaia] action=dream_schedule scope=#{key} status=held reason=confirmation_required" }
            return { reason: :confirmation_required }
          end

          live = runtime.call(identity: identity, context_key: key)
          activity = dream_activity(context: context, schedule: row, view: nil, live: live)
          log.debug do
            "[gaia] action=dream_schedule scope=#{key} status=#{activity[:status]} reason=#{activity[:reason]} " \
              "next_due_at=#{activity[:next_due_at]}"
          end
          row.slice(:context_key, :clock).merge(activity.slice(:reason, :next_due_at))
        end

        def advance_idle_clock(identity:, context_key:, clock:, **)
          return unless clock

          deferred = false
          result = @store.update(identity: identity) do |state, _|
            row = scheduled_projects(state: state).find { |item| item[:context_key] == context_key }
            next { recorded: false } unless row && row[:clock][:last_signal_at] == clock[:last_signal_at]

            deferred = clock[:last_dream_deferred_at] != row[:clock][:last_dream_deferred_at]
            row[:clock] = clock
            { recorded: true }
          end
          if result[:recorded] && deferred && clock[:last_dream_deferred_at]
            log.debug do
              "[gaia] action=save_dream_clock scope=#{context_key} deferred_at_us=#{clock[:last_dream_deferred_at]}"
            end
          elsif !result[:recorded]
            log.debug do
              "[gaia] action=save_dream_clock scope=#{context_key} status=skipped " \
                "reason=#{result[:reason] || :signal_changed}"
            end
          end
          result
        end

        private

        # The sensory buffer is process-local. Checkpoint the real contact in
        # the same transaction as its evidence, without advancing a heartbeat
        # or manufacturing a signal from a later measurement recovery.
        def remember_contact_clock!(state:, turn:, metadata:, changes:)
          return unless clock_contact?(turn:, metadata:)

          key = turn.fetch(:key)
          previous = scheduled_projects(state: state).find { |row| row[:context_key] == key }
          return if changes.empty? && !previous

          remember_idle_clock!(state: state, context_key: key, clock: contact_clock(previous: previous),
                               conversation: turn.fetch(:conversation))
          log.debug { "[gaia] action=save_contact_clock scope=#{key} event_id=#{turn.fetch(:input_id)}" }
        end

        def clock_contact?(turn:, metadata:)
          @registry && metadata[:channel_id] && metadata[:received_at].is_a?(Time) && !turn[:withdrawal]
        end

        def contact_clock(previous: nil)
          tick = Legion::Extensions::Tick::Helpers::State.new
          tick.restore_idle_clock(clock: previous.fetch(:clock)) if previous
          tick.record_signal(source_type: :human_direct)
          tick.transition_to(new_mode: :full_active)
          tick.idle_clock
        end

        # A deferred reader can confirm the first need before Tick sees the
        # signal. Only adopt its original admission time, never worker time.
        def confirm_contact_clock!(state:, input:, profile:, applied:)
          return unless applied[:recorded] && applied[:evidence_changes].any?

          key = input.fetch(:interpretation_key)
          # The accepted interpretation already verifies the original event.
          # A neutral contact can be newer without having started this clock.
          return unless key[:contact_clock] && profile.context[:key] == input[:scope]
          return if scheduled_projects(state: state).any? { |row| row[:context_key] == input[:scope] }

          remember_idle_clock!(state:, context_key: input[:scope], clock: key[:contact_clock],
                               conversation: key.fetch(:conversation))
          log.debug { "[gaia] action=confirm_contact_clock scope=#{input[:scope]} event_id=#{input[:event_id]}" }
        end

        def scheduled_projects(state:, **)
          latest = state&.dig(:idle_schedule)
          return [] unless latest.is_a?(Hash)

          older = latest.fetch(:projects, [])
          older = [] unless older.is_a?(Array) && older.length <= Legion::Gaia::Settings::MIND_PROJECT_LIMIT
          keys = state[:contexts].map { |context| context[:key] }
          valid = [latest, *older.reverse].select do |item|
            item.is_a?(Hash) && item[:clock].is_a?(Hash) && keys.include?(item[:context_key])
          end
          valid.uniq { |item| item[:context_key] }.reverse
        end

        def remember_idle_clock!(state:, context_key:, clock:, conversation:, **)
          projects = scheduled_projects(state: state)
          previous = projects.find { |row| row[:context_key] == context_key }
          earlier = projects.filter_map do |row|
            row.slice(:context_key, :clock, :settled, :conversation) unless row[:context_key] == context_key
          end
          state[:idle_schedule] = { context_key: context_key, clock: clock, conversation: conversation }
          # A contact resets idle time. Only a different eligible projection
          # or a new open decision needs another completed review.
          state[:idle_schedule][:settled] = previous[:settled] if previous&.key?(:settled)
          state[:idle_schedule][:projects] = earlier if earlier.any?
        end
      end
    end
  end
end
