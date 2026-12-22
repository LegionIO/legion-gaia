# frozen_string_literal: true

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
          return { reason: :invalid_project } unless valid_project?(project)

          key = project ? @store.digest(parts: ['project', project]) : Legion::Gaia::Mind::Experience::GLOBAL
          state = @store.read(identity: identity)
          row = scheduled_projects(state: state).find { |item| item[:context_key] == key }
          return { reason: :no_signal } unless row

          context = state[:contexts].find { |item| item[:key] == key }
          return { reason: :confirmation_required } if review_held?(context: context)

          live = runtime.call(identity: identity, context_key: key)
          activity = dream_activity(context: context, schedule: row, view: nil, live: live)
          row.slice(:context_key, :clock).merge(activity.slice(:reason, :next_due_at))
        end

        def advance_idle_clock(identity:, context_key:, clock:, **)
          return unless clock

          @store.update(identity: identity) do |state, _|
            row = scheduled_projects(state: state).find { |item| item[:context_key] == context_key }
            next { recorded: false } unless row && row[:clock][:last_signal_at] == clock[:last_signal_at]

            row[:clock] = clock
            { recorded: true }
          end
        end

        private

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
          earlier = scheduled_projects(state: state).filter_map do |row|
            row.slice(:context_key, :clock, :settled, :conversation) unless row[:context_key] == context_key
          end
          state[:idle_schedule] = { context_key: context_key, clock: clock, conversation: conversation }
          state[:idle_schedule][:projects] = earlier if earlier.any?
        end
      end
    end
  end
end
