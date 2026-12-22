# frozen_string_literal: true

require 'timeout'
require 'legion/logging/helper'
require 'legion/llm'
require 'legion/gaia/output_frame'
require 'legion/gaia/settings'

module Legion
  module Gaia
    # The dispatcher owns queued operator requests. A route that delays a
    # request leaves it here, never in a second queue of rendered frames.
    module ProactiveQueue
      include Legion::Logging::Helper

      def pending_buffer(**)
        @mutex.synchronize { @pending_buffer.map { |entry| entry[:intent] } }
      end

      def queue_intent(intent:, **)
        entry = pending_entry(intent: intent)
        # Operators can retain a proposal for review. Only an explicitly
        # bound, completed reply can ever enter heartbeat delivery.
        return retain(entry: entry) unless intent[:in_reply_to]
        return withheld(:duplicate) unless claim(entry: entry, queued: false)

        dispatch_claim(entry: entry, compose: true, enqueue: true)
      end

      def drain_pending(**)
        @mutex.synchronize do
          items = @pending_buffer.map { |entry| entry[:intent] }
          @pending_buffer.clear
          items
        end
      end

      def process_pending(**)
        entries = @mutex.synchronize { @pending_buffer.dup }
        entries.filter_map do |entry|
          # Never drain the suffix up front. A blocked owner, a concurrent
          # pass or an exception leaves every other request in place.
          next unless entry[:frame] && claim(entry: entry, queued: true)

          dispatch_claim(entry: entry)
        end
      end

      def erase_identity!(identity:, **)
        @mutex.synchronize do
          @pending_buffer.delete_if { |entry| entry[:intent][:identity] == identity }
          @dispatch_log.delete_if { |row| row[:identity] == identity }
          @ignored.delete_if { |key, _| key.first == identity }
        end
      end

      def clear(**)
        @mutex.synchronize do
          @retired = true
          @pending_buffer.clear
          @dispatch_log.clear
          @ignored.clear
        end
      end

      private

      def pending_entry(intent:)
        raise ArgumentError, 'intent must be a Hash' unless intent.is_a?(Hash)

        copy = snapshot(intent)
        { intent: copy, at: Time.now.utc, owner: copy.values_at(:identity, :channel_id),
          operation: copy.values_at(:identity, :channel_id, :in_reply_to) }
      end

      def snapshot(value)
        case value
        when Hash then value.transform_values { |v| snapshot(v) }.freeze
        when Array then value.map { |v| snapshot(v) }.freeze
        when String then value.dup.freeze
        else value
        end
      end

      def claim(entry:, queued:)
        @mutex.synchronize do
          return false if @retired || @active.key?(entry[:owner])

          if queued
            index = @pending_buffer.index { |item| item.equal?(entry) }
            return false unless index

            @pending_buffer.delete_at(index)
          elsif duplicate?(entry: entry)
            return false
          end
          @active[entry[:owner]] = entry
          true
        end
      end

      def duplicate?(entry:)
        entry[:intent][:in_reply_to] && @pending_buffer.any? { |item| item[:operation] == entry[:operation] }
      end

      def retain(entry:)
        capacity = Legion::Settings[:gaia][:proactive][:max_pending]
        @mutex.synchronize do
          return { queued: false, reason: :retired } if @retired
          return { queued: false, reason: :duplicate } if duplicate?(entry: entry)
          return { queued: false, reason: :queue_full } if capacity.zero?

          if @pending_buffer.size >= capacity
            # Preserve the old bounded review buffer for unaddressed items.
            index = @pending_buffer.index { |item| item[:intent][:identity].nil? }
            return { queued: false, reason: :queue_full } unless index

            @pending_buffer.delete_at(index)
          end
          @pending_buffer << entry
          { queued: true, pending: @pending_buffer.size, evicted: !index.nil? }
        end
      end
    end

    # Operator-directed replies may use only a live original request binding.
    # A learned relationship or a generated intention is never a destination.
    class ProactiveDispatcher
      include Legion::Logging::Helper
      include Legion::LLM::Helper
      include Legion::Gaia::ProactiveQueue

      DAY_WINDOW = 86_400

      attr_reader :max_per_day, :min_interval, :ignore_cooldown

      def initialize(max_per_day: Legion::Settings[:gaia][:proactive][:max_per_day],
                     min_interval: Legion::Settings[:gaia][:proactive][:min_interval],
                     ignore_cooldown: Legion::Settings[:gaia][:proactive][:ignore_cooldown], **)
        @max_per_day     = max_per_day
        @min_interval    = min_interval
        @ignore_cooldown = ignore_cooldown
        @dispatch_log    = []
        @pending_buffer  = []
        @last_ignored_at = nil
        @ignored         = {}
        @active          = {}
        @retired         = false
        @mutex           = Mutex.new
      end

      def status(**)
        { outbound: :reply_only, automatic: false, pending: @mutex.synchronize { @pending_buffer.size } }
      end

      def can_dispatch?(identity: nil, channel_id: nil, **)
        @mutex.synchronize do
          return false if @retired

          prune_old_dispatches!
          rows = history(identity: identity, channel_id: channel_id)
          return false if rows.size >= @max_per_day
          return false if rows.any? && (Time.now.utc - rows.last[:at]) < @min_interval

          ignored_at = identity ? @ignored[[identity, channel_id]] : @last_ignored_at
          !ignored_at || (Time.now.utc - ignored_at) >= @ignore_cooldown
        end
      end

      def record_dispatch!(identity: nil, channel_id: nil, delivery_id: nil, **)
        @mutex.synchronize do
          return false if @retired

          prune_old_dispatches!
          if identity
            return false unless channel_id && identifier?(delivery_id)
            return false if history(identity: identity, channel_id: channel_id).any? { |row| row[:id] == delivery_id }
          end
          @dispatch_log << { at: Time.now.utc, identity: snapshot(identity), channel_id: snapshot(channel_id),
                             id: snapshot(delivery_id) }
          true
        end
      end

      def record_ignored!(identity: nil, channel_id: nil, delivery_id: nil, **)
        @mutex.synchronize do
          return false if @retired

          unless identity
            return false if channel_id || delivery_id

            @last_ignored_at = Time.now.utc
            return true
          end

          prune_old_dispatches!
          row = history(identity: identity, channel_id: channel_id).find { |item| item[:id] == delivery_id }
          return false unless row && !row[:dismissed]

          row[:dismissed] = true
          @ignored[[identity, channel_id]] = Time.now.utc
          true
        end
      end

      def dispatches_today(identity: nil, channel_id: nil, **)
        @mutex.synchronize do
          prune_old_dispatches!
          history(identity: identity, channel_id: channel_id).size
        end
      end

      def dispatch_with_gate(intent:, **)
        entry = pending_entry(intent: intent)
        return withheld(:duplicate) unless claim(entry: entry, queued: false)

        dispatch_claim(entry: entry, compose: true)
      end

      private

      def history(identity:, channel_id:)
        return @dispatch_log unless identity

        @dispatch_log.select { |item| item[:identity] == identity && item[:channel_id] == channel_id }
      end

      def prune_old_dispatches!
        cutoff = Time.now.utc - DAY_WINDOW
        @dispatch_log.reject! { |entry| entry[:at] < cutoff }
        @ignored.delete_if { |_, at| Time.now.utc - at >= @ignore_cooldown }
      end

      def dispatch_claim(entry:, compose: false, enqueue: false)
        intent = entry[:intent]
        frame = entry[:frame] ||= reply_frame(intent: intent)
        return withheld(:no_bound_reply) unless frame

        router = Legion::Gaia.output_router
        return withheld(:stale_reply) unless router&.bound_reply?(output_frame: frame)
        return withheld(:expired) if expired?(entry: entry)

        budget = { identity: intent[:identity], channel_id: frame.channel_id }
        decision = router.notification_gate.evaluate(frame: frame)
        return withheld(decision) unless %i[deliver delay].include?(decision)

        unless can_dispatch?(**budget)
          return withheld(:rate_limited) unless frame.content

          return postpone(entry: entry, reason: :rate_limited)
        end

        unless frame.content
          return withheld(:no_content) unless compose

          content = generate_content(intent)
          return withheld(:no_content) unless content

          entry[:frame] = frame.with(content: content.dup.freeze)
        end

        submit(entry: entry, router: router, budget: budget, enqueue: enqueue)
      rescue IOError, SystemCallError, Timeout::Error => e
        handle_exception(e, level: :warn, operation: 'gaia.proactive_dispatcher.dispatch_with_gate')
        withheld(:delivery_failed)
      ensure
        @mutex.synchronize { @active.delete(entry[:owner]) }
      end

      def submit(entry:, router:, budget:, enqueue:)
        frame = entry.fetch(:frame)
        return withheld(:expired) if expired?(entry: entry)
        return withheld(:stale_reply) unless router.bound_reply?(output_frame: frame)
        return postpone(entry: entry, reason: :rate_limited) unless can_dispatch?(**budget)

        return retain(entry: entry) if enqueue

        result = router.route(output_frame: frame, queue_delay: false)
        return postpone(entry: entry, reason: :delayed) if result[:reason] == :delayed
        return withheld(result[:reason] || :delivery_failed) unless result[:delivered] == true && !result[:error]

        id = result[:message_id] || result[:ts] || result[:id]
        return withheld(:unconfirmed_delivery) unless record_dispatch!(**budget, delivery_id: id)

        { dispatched: true, delivered: true, delivery_id: id, channel_id: frame.channel_id,
          user_id: frame.metadata[:identity], result: result, content: frame.content }
      end

      def reply_frame(intent:)
        return unless intent.values_at(:identity, :conversation_id, :in_reply_to).all? { |id| identifier?(id) }
        return unless intent[:channel_id].is_a?(Symbol) || identifier?(intent[:channel_id])
        return if intent[:target_user] || intent[:proactive]
        return if intent[:trigger] && !intent[:trigger].is_a?(Hash)
        return if intent.key?(:content) && !identifier?(intent[:content])

        metadata = intent.slice(:identity, :conversation_id, :tenant_id, :team_id, :user_id, :slack_channel,
                                :slack_thread_ts, :context_key)
        priority = intent[:priority] || intent.dig(:trigger, :priority)
        metadata[:priority] = priority if priority
        Legion::Gaia::OutputFrame.new(content: intent[:content], channel_id: intent[:channel_id].to_sym,
                                      in_reply_to: intent[:in_reply_to], metadata: metadata.freeze)
      end

      def identifier?(id)
        id.is_a?(String) && id.valid_encoding? && !id.strip.empty?
      end

      def expired?(entry:)
        Time.now.utc >= entry[:at] + Legion::Settings[:gaia][:notifications][:max_delay]
      end

      def postpone(entry:, reason:)
        result = retain(entry: entry)
        withheld(result.fetch(:reason, reason)).merge(result)
      end

      def withheld(reason)
        { dispatched: false, delivered: false, reason: reason }
      end

      def generate_content(intent)
        return unless llm_connected?

        trigger = intent[:trigger]
        return unless trigger.is_a?(Hash) && trigger[:reason]

        prompt = build_prompt(trigger[:reason], trigger[:content])
        result = llm_chat(message: prompt, tools: [], tool_choice: { mode: :none }, debate: false,
                          caller: { requested_by: { type: :service, identity: 'gaia:reply' } })
        return unless result.is_a?(Legion::LLM::Inference::Response) && result.tools == []
        return unless result.stop.is_a?(Hash) && %i[end_turn stop_sequence].include?(result.stop[:reason])
        return unless result.message.is_a?(Hash) && result.message[:role] == :assistant

        text = result.message[:content]
        text if identifier?(text)
      rescue IOError, SystemCallError, Timeout::Error, Legion::LLM::ProviderError, Legion::LLM::ProviderDown,
             Legion::LLM::RoutingUnavailable, Legion::LLM::RateLimitError, Legion::LLM::ContextOverflow,
             Legion::LLM::DaemonUnavailableError, Legion::LLM::Errors::NoLaneAvailable,
             Legion::LLM::Errors::EscalationExhausted, Legion::LLM::Errors::RoutingRejected => e
        handle_exception(e, level: :warn, operation: 'gaia.proactive_dispatcher.generate_content')
        nil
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
    end
    private_constant :ProactiveQueue
  end
end
