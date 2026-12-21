# frozen_string_literal: true

require 'timeout'
require 'legion/logging/helper'
require 'legion/llm'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class ProactiveDispatcher
      include Legion::Logging::Helper

      DAY_WINDOW = 86_400 # 24 hours

      attr_reader :max_per_day, :min_interval, :ignore_cooldown, :pending_buffer

      def initialize(max_per_day: Legion::Settings[:gaia][:proactive][:max_per_day],
                     min_interval: Legion::Settings[:gaia][:proactive][:min_interval],
                     ignore_cooldown: Legion::Settings[:gaia][:proactive][:ignore_cooldown], **)
        @max_per_day     = max_per_day
        @min_interval    = min_interval
        @ignore_cooldown = ignore_cooldown
        @dispatch_log    = []
        @pending_buffer  = []
        @last_ignored_at = nil
        @mutex           = Mutex.new
      end

      def can_dispatch?
        @mutex.synchronize do
          prune_old_dispatches!
          return false if @dispatch_log.size >= @max_per_day
          return false if @dispatch_log.any? && (Time.now.utc - @dispatch_log.last[:at]) < @min_interval
          return false if @last_ignored_at && (Time.now.utc - @last_ignored_at) < @ignore_cooldown
        end

        true
      end

      def record_dispatch!
        count = @mutex.synchronize do
          prune_old_dispatches!
          @dispatch_log << { at: Time.now.utc }
          @dispatch_log.size
        end
        log.info("ProactiveDispatcher recorded dispatch count=#{count}")
      end

      def record_ignored!
        @mutex.synchronize { @last_ignored_at = Time.now.utc }
        log.info('ProactiveDispatcher recorded ignored interaction')
      end

      def dispatches_today
        @mutex.synchronize do
          prune_old_dispatches!
          @dispatch_log.size
        end
      end

      def queue_intent(intent:, **)
        capacity = Legion::Settings[:gaia][:proactive][:max_pending]
        pending = @mutex.synchronize do
          @pending_buffer << intent
          @pending_buffer.shift(@pending_buffer.size - capacity) if @pending_buffer.size > capacity
          @pending_buffer.size
        end
        log.info("ProactiveDispatcher queued intent reason=#{intent.dig(:trigger,
                                                                        :reason)} pending=#{pending}")
      end

      def drain_pending
        drained = @mutex.synchronize do
          copy = @pending_buffer.dup
          @pending_buffer.clear
          copy
        end
        log.info("ProactiveDispatcher drained pending count=#{drained.size}") if drained.any?
        drained
      end

      def dispatch_with_gate(intent:, **)
        unless can_dispatch?
          log.info("ProactiveDispatcher skipped intent reason=#{intent.dig(:trigger, :reason)} status=rate_limited")
          return { dispatched: false, reason: :rate_limited }
        end

        content = generate_content(intent)
        unless content
          log.info("ProactiveDispatcher skipped intent reason=#{intent.dig(:trigger, :reason)} status=no_content")
          return { dispatched: false, reason: :no_content }
        end

        partner_id = resolve_partner_id
        channel_id = resolve_partner_channel
        target_failure = validate_dispatch_target(intent, partner_id: partner_id, channel_id: channel_id)
        return target_failure if target_failure

        result = Legion::Gaia::Proactive.send_notification(
          content: content,
          priority: intent.dig(:trigger, :priority) || :low,
          channel_id: channel_id,
          user_id: partner_id
        )

        delivery_failure = failed_dispatch_response(
          result: result, partner_id: partner_id, channel_id: channel_id, content: content
        )
        return delivery_failure if delivery_failure

        record_dispatch!
        log.info('ProactiveDispatcher dispatched intent')
        { dispatched: true, content: content, result: result, user_id: partner_id, channel_id: channel_id }
      rescue IOError, SystemCallError, Timeout::Error => e
        handle_exception(e, level: :warn, operation: 'gaia.proactive_dispatcher.dispatch_with_gate')
        { dispatched: false, reason: :error, error: :delivery_failed }
      end

      private

      def prune_old_dispatches!
        cutoff = Time.now.utc - DAY_WINDOW
        @dispatch_log.reject! { |entry| entry[:at] < cutoff }
      end

      def generate_content(intent)
        trigger = intent[:trigger] || {}
        reason  = trigger[:reason]
        content = trigger[:content]

        prompt = build_prompt(reason, content)
        return prompt unless Legion::LLM.started?

        result = Legion::LLM.ask(message: prompt)
        result&.content || prompt
      rescue IOError, SystemCallError, Timeout::Error, Legion::LLM::ProviderError, Legion::LLM::ProviderDown,
             Legion::LLM::RoutingUnavailable, Legion::LLM::RateLimitError, Legion::LLM::ContextOverflow,
             Legion::LLM::DaemonUnavailableError, Legion::LLM::Errors::NoLaneAvailable,
             Legion::LLM::Errors::EscalationExhausted => e
        handle_exception(e, level: :warn, operation: 'gaia.proactive_dispatcher.generate_content')
        prompt
      end

      def build_prompt(reason, content)
        case reason
        when :insight
          "I had an interesting insight I'd like to share with you: #{content}"
        when :check_in
          'I noticed you have been away longer than usual. Just checking in — hope everything is well.'
        when :milestone
          "Something noteworthy happened in our relationship: #{content}"
        when :curiosity
          "I have been thinking about something and wanted to ask: #{content}"
        else
          'I wanted to reach out and connect.'
        end
      end

      def resolve_partner_id
        # Use partner_entry for deterministic selection when multiple partner bonds exist
        # (§9.6): prefers entries with channel_identity, then primary priority, then first.
        bond = Legion::Gaia::BondRegistry.partner_entry
        return nil unless bond

        # Use channel_identity when present: channel APIs (Teams, Slack) need
        # channel-native user IDs, not principal UUIDs. Falls back to :identity.
        Legion::Gaia::BondRegistry.channel_identity(identity: bond[:identity])
      end

      def resolve_partner_channel
        bond = Legion::Gaia::BondRegistry.partner_entry
        bond&.dig(:preferred_channel) || bond&.dig(:last_channel)
      end

      def validate_dispatch_target(intent, partner_id:, channel_id:)
        unless partner_id
          log.info("ProactiveDispatcher skipped intent reason=#{intent.dig(:trigger, :reason)} status=no_partner")
          return { dispatched: false, reason: :no_partner }
        end
        return nil if channel_id

        log.warn(
          "ProactiveDispatcher skipped intent reason=#{intent.dig(:trigger, :reason)} status=no_partner_channel"
        )
        { dispatched: false, reason: :no_partner_channel, user_id: partner_id }
      end

      def failed_dispatch_response(result:, partner_id:, channel_id:, content:)
        return nil if notification_delivered?(result, channel_id: channel_id)

        reason = notification_failure_reason(result, channel_id: channel_id)
        log.warn('ProactiveDispatcher delivery failed')
        {
          dispatched: false,
          reason: reason,
          content: content,
          result: result,
          user_id: partner_id,
          channel_id: channel_id
        }
      end

      def notification_delivered?(result, channel_id:)
        channel_result = extract_channel_result(result, channel_id: channel_id)
        return false if channel_result.nil?
        return false if channel_result[:error]
        return channel_result[:delivered] unless channel_result[:delivered].nil?

        true
      end

      def notification_failure_reason(result, channel_id:)
        channel_result = extract_channel_result(result, channel_id: channel_id)
        return :delivery_failed unless channel_result.is_a?(Hash)

        channel_result[:reason] || channel_result[:error] || :delivery_failed
      end

      def extract_channel_result(result, channel_id:)
        return result unless result.is_a?(Hash)

        result[channel_id] || result[channel_id.to_sym] || result[channel_id.to_s] || result
      end
    end
  end
end
