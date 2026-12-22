# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class NotificationGate
      class BehavioralEvaluator
        include Legion::Logging::Helper

        def initialize(policy: Legion::Settings[:gaia][:notifications], **)
          @values = policy.fetch(:priority_values)
          @thresholds = policy.fetch(:behavioral_thresholds)
          @modifier = policy.fetch(:threshold_modifier)
          @idle_window = policy.fetch(:idle_window)
          @arousal = nil
          @idle_seconds = nil
        end

        def update_arousal(value)
          @arousal = value.to_f.clamp(0.0, 1.0)
        end

        def update_idle_seconds(seconds)
          @idle_seconds = seconds.to_f
        end

        def notification_score
          signals = []
          signals << arousal_signal if @arousal
          signals << idle_signal if @idle_seconds

          return 0.0 if signals.empty?

          signals.sum / signals.size
        end

        # The score and modifier are nonnegative. A priority below its
        # minimum can never pass, even when the person is completely idle.
        def reachable?(priority:, **)
          @values.fetch(priority, @values[:normal]) >= @thresholds.fetch(priority, @thresholds[:normal])
        end

        def should_deliver?(priority: :normal, **)
          threshold = @thresholds.fetch(priority, @thresholds[:normal]) + (notification_score * @modifier)
          @values.fetch(priority, @values[:normal]) >= threshold
        end

        private

        def arousal_signal
          @arousal.clamp(0.0, 1.0)
        end

        def idle_signal
          (1.0 - (@idle_seconds / @idle_window)).clamp(0.0, 1.0)
        end
      end
    end
  end
end
