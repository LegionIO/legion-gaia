# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/settings'
require 'legion/gaia/notification_gate/behavioral_evaluator'
require 'legion/gaia/notification_gate/delay_queue'
require 'legion/gaia/notification_gate/presence_evaluator'
require 'legion/gaia/notification_gate/schedule_evaluator'

module Legion
  module Gaia
    class NotificationGate
      include Legion::Logging::Helper

      PRIORITY_VALUES = { critical: 1.0, urgent: 0.8, normal: 0.5, low: 0.2, ambient: 0.0 }.freeze

      attr_reader :behavioral_evaluator, :presence_evaluator, :schedule_evaluator, :delay_queue

      def initialize(settings: Legion::Gaia::Settings.default, **)
        options = Legion::Settings::DeepMerge.merge_defaults(
          defaults: Legion::Gaia::Settings.default_notifications, settings: settings[:notifications].to_h
        )
        quiet = options[:quiet_hours]
        @enabled = options[:enabled]
        @priority_override = options[:priority_override]
        @schedule_evaluator = Legion::Gaia::NotificationGate::ScheduleEvaluator.new(
          schedule: quiet[:enabled] ? quiet[:schedule] : []
        )
        @delay_queue = Legion::Gaia::NotificationGate::DelayQueue.new(
          max_size: options[:delay_queue_max], max_delay: options[:max_delay]
        )
        @presence_evaluator = Legion::Gaia::NotificationGate::PresenceEvaluator.new
        @behavioral_evaluator = Legion::Gaia::NotificationGate::BehavioralEvaluator.new
      end

      def evaluate(frame:, **)
        identity = frame.metadata[:identity]
        return :discard if identity && Legion::Gaia::BondRegistry.blocked?(identity: identity)

        return :deliver unless @enabled
        return :deliver if priority_overrides?(frame)
        return :delay if @schedule_evaluator.quiet?

        priority = frame.metadata[:priority] || :normal
        return :delay unless @presence_evaluator.delivery_allowed?(priority: priority)
        return :delay unless @behavioral_evaluator.should_deliver?(priority: priority)

        :deliver
      end

      def update_behavioral(arousal: nil, idle_seconds: nil)
        @behavioral_evaluator.update_arousal(arousal) if arousal
        @behavioral_evaluator.update_idle_seconds(idle_seconds) if idle_seconds
      end

      def update_presence(availability:, activity: nil)
        @presence_evaluator.update(availability: availability, activity: activity)
      end

      def enqueue(frame:, **)
        metadata = frame.metadata.transform_values { |value| value.is_a?(String) ? value.dup.freeze : value }
        @delay_queue.enqueue(frame.with(metadata: metadata.freeze))
      end

      def erase_identity!(identity:, **)
        @delay_queue.erase_identity!(identity: identity)
      end

      def process_delayed(**)
        candidates = @delay_queue.drain_expired

        unless @schedule_evaluator.quiet?
          flushed = @delay_queue.flush
          candidates.concat(flushed)
        end

        deliverable = []
        candidates.each do |entry|
          frame = entry[:frame]
          case evaluate(frame: frame)
          when :deliver
            deliverable << frame
          when :delay
            @delay_queue.requeue(entry)
          end
        end
        deliverable
      end

      def flush
        @delay_queue.flush.map { |e| e[:frame] }
      end

      def pending_count
        @delay_queue.size
      end

      def status
        {
          schedule: !@schedule_evaluator.quiet?,
          presence: @presence_evaluator.availability,
          behavioral: @behavioral_evaluator.notification_score
        }
      end

      private

      def priority_overrides?(frame)
        priority = frame.metadata[:priority] || :normal
        frame_value = PRIORITY_VALUES[priority] || PRIORITY_VALUES[:normal]
        override_value = PRIORITY_VALUES[@priority_override] || PRIORITY_VALUES[:urgent]
        frame_value >= override_value
      end
    end
  end
end
