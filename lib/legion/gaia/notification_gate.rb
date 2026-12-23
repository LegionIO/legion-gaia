# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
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

      attr_reader :behavioral_evaluator, :presence_evaluator, :schedule_evaluator, :delay_queue

      def initialize(settings: {}, **)
        options = Legion::Settings.with_overlay(gaia: settings.to_h) { Legion::Settings[:gaia][:notifications] }
        Legion::Gaia::Settings.validate_notifications!(policy: options)
        @notification_policy = options
        quiet = options[:quiet_hours]
        @enabled = options[:enabled]
        @presence_ttl = options.fetch(:presence_ttl)
        order = Legion::Gaia::NotificationGate::PresenceEvaluator::PRIORITY_ORDER
        @priority_override = order.fetch(options[:priority_override].to_s.to_sym) do
          raise ArgumentError, 'invalid gaia.notifications.priority_override'
        end
        @schedule_evaluator = Legion::Gaia::NotificationGate::ScheduleEvaluator.new(
          schedule: quiet[:enabled] ? quiet[:schedule] : []
        )
        @delay_queue = Legion::Gaia::NotificationGate::DelayQueue.new(
          max_size: options[:delay_queue_max], max_delay: options[:max_delay],
          max_pending_per_owner: options[:max_pending_per_owner]
        )
        @presence_evaluator = Legion::Gaia::NotificationGate::PresenceEvaluator.new
        @behavioral_evaluator = Legion::Gaia::NotificationGate::BehavioralEvaluator.new(policy: options)
        @defaults = { presence: @presence_evaluator, behavior: @behavioral_evaluator }.freeze
        @scopes = Concurrent::AtomicReference.new({}.freeze)
      end

      def evaluate(output = nil, frame: output, **)
        return :retired if retired?

        identity = frame.metadata[:identity]
        return :discard if identity && Legion::Gaia::BondRegistry.blocked?(identity: identity)
        return :paused if identity && paused?
        return :deliver unless @enabled

        priority = frame.metadata.fetch(:priority, :normal).to_s.to_sym
        order = Legion::Gaia::NotificationGate::PresenceEvaluator::PRIORITY_ORDER
        return :deliver if order.fetch(priority, order[:normal]) >= @priority_override

        # Changing a score cannot promote a priority past quiet hours.
        values = observations(identity: identity, channel_id: frame.channel_id)
        return :withheld unless values[:behavior].reachable?(priority: priority)
        return :delay if @schedule_evaluator.quiet?

        presence = values[:presence]
        return :delay unless presence.stale?(max_age: @presence_ttl) || presence.delivery_allowed?(priority: priority)
        return :delay unless values[:behavior].should_deliver?(priority: priority)

        :deliver
      end

      def update_behavioral(arousal: nil, idle_seconds: nil, identity: nil, channel_id: nil, **)
        evaluator = observations(identity: identity, channel_id: channel_id, create: true)[:behavior]
        evaluator.update_arousal(arousal) if arousal
        evaluator.update_idle_seconds(idle_seconds) if idle_seconds
      end

      def update_presence(availability:, activity: nil, identity: nil, channel_id: nil, **)
        evaluator = observations(identity: identity, channel_id: channel_id, create: true)[:presence]
        evaluator.update(availability: availability, activity: activity)
      end

      def enqueue(output = nil, frame: output, **)
        return :retired if retired?

        snapshot = frame.with(
          id: detached(frame.id), in_reply_to: detached(frame.in_reply_to), content: detached(frame.content),
          channel_id: detached(frame.channel_id), metadata: detached(frame.metadata),
          session_continuity_id: detached(frame.session_continuity_id), channel_hints: detached(frame.channel_hints)
        )
        displaced = @delay_queue.enqueue(frame: snapshot)
        reason = displaced ? displaced.fetch(:reason, :evicted) : :delayed
        context = { conv_id: snapshot.metadata[:conversation_id], exchange_id: snapshot.metadata[:exchange_id] }
        log.debug("Delay queue frame=#{snapshot.id} channel=#{snapshot.channel_id} decision=#{reason}", **context)
        if %i[delayed evicted].include?(reason)
          log.info("Notification queued frame=#{snapshot.id} pending=#{@delay_queue.size}", **context)
        end
        reason
      end

      def erase_identity!(identity:, **)
        owner = identity.to_s
        @scopes.update do |scopes|
          return 0 unless scopes

          scopes.reject { |key, _| key.first == owner }.freeze
        end
        @delay_queue.erase_identity!(identity: owner)
      end

      alias erase_identity erase_identity!

      def clear(**)
        @delay_queue.clear(retire: true)
        @scopes.set(nil)
        {}
      end

      def retired?(**) = @delay_queue.retired?

      # Leave every blocked item in place with its original deadline. The
      # router claims a single eligible item immediately before delivery.
      def process_delayed(current_reply: nil, **)
        @delay_queue.pending.filter_map do |entry|
          frame = entry[:frame]
          decision = readiness(entry: entry, current_reply: current_reply)
          next if decision == :delay
          next unless @delay_queue.take(entry: entry)

          waited = Time.now.utc - entry[:queued_at]
          log.info("Notification dequeued frame=#{frame.id} decision=#{decision} wait_ms=#{(waited * 1000).round(2)}",
                   conv_id: frame.metadata[:conversation_id], exchange_id: frame.metadata[:exchange_id])
          next yield(frame, entry, decision) if block_given?

          frame if decision == :deliver
        end
      end

      def flush(**)
        @delay_queue.flush.filter_map do |entry|
          frame = entry[:frame]
          next if retired? || @delay_queue.expired?(entry: entry)
          next if %i[discard paused withheld].include?(evaluate(frame: frame))

          frame
        end
      end

      def pending_count(**)
        @delay_queue.size
      end

      def status(**)
        {
          schedule: !@schedule_evaluator.quiet?,
          presence: @presence_evaluator.stale?(max_age: @presence_ttl) ? nil : @presence_evaluator.availability,
          behavioral: @behavioral_evaluator.notification_score
        }
      end

      private

      def readiness(entry:, current_reply:)
        return :expired if @delay_queue.expired?(entry: entry)

        frame = entry[:frame]
        decision = evaluate(frame: frame)
        return decision unless current_reply && %i[delay deliver].include?(decision)
        return :stale_reply unless current_reply.call(output_frame: frame)

        decision
      end

      def paused?
        settings = Legion::Settings[:gaia]
        settings[:enabled] != true || settings[:learning][:enabled] != true
      end

      def observations(identity:, channel_id:, create: false)
        return @defaults unless identity

        scopes = @scopes.get
        key = [identity.to_s, channel_id]
        existing = scopes&.[](key)
        return existing if existing
        return scopes&.[]([key.first, nil]) || @defaults unless create

        key = key.map { |value| value.is_a?(String) ? value.dup.freeze : value }.freeze
        limit = Legion::Settings[:gaia][:tick][:signal_capacity]
        pair = {
          presence: Legion::Gaia::NotificationGate::PresenceEvaluator.new,
          behavior: Legion::Gaia::NotificationGate::BehavioralEvaluator.new(policy: @notification_policy)
        }.freeze
        @scopes.update do |active|
          return pair unless active
          return active[key] if active.key?(key)

          updated = active.merge(key => pair)
          (updated.size - limit).times { updated.shift }
          updated.freeze
        end
        pair
      end

      def detached(value)
        case value
        when String then value.dup.freeze
        when Hash then value.transform_values { |item| detached(item) }.freeze
        when Array then value.map { |item| detached(item) }.freeze
        else value
        end
      end
    end
  end
end
