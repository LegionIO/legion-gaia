# frozen_string_literal: true

require 'legion/gaia/mind/future_records'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      module PreservedMeasurements
        include Legion::Logging::Helper

        private

        def commit_measurements(context, fresh)
          planned = Legion::Gaia::Mind::FutureRecords.measurement_plan(
            existing: context.fetch(:release_measurements, []), fresh:, limit: Legion::Gaia::Settings::MIND_RECORD_LIMIT
          )
          return unless planned

          context.delete(:pending_release_check)
          context[:pending] = true
          context[:goal_operation].merge!(status: fresh.empty? ? 'stale' : 'checked', at: Time.now.to_i)
          return :duplicate if fresh.empty?

          context[:release_measurements] = planned
          context[:prepared].reject! do |item|
            !Legion::Gaia::Mind::FutureRecords.version_two?(row: item) &&
              item[:task] == 'release_review' && item[:focus] == fresh.first[:focus]
          end
          :checked
        end
      end
    end
  end
end
