# frozen_string_literal: true

require 'timeout'
require 'legion/gaia/channel_adapter'
require 'legion/logging/helper'

module Legion
  module Gaia
    class OutputRouter
      include Legion::Logging::Helper

      attr_reader :channel_registry, :renderer, :notification_gate

      def initialize(channel_registry:, renderer: nil, notification_gate: nil, **, &current_reply)
        @channel_registry = channel_registry
        @renderer = renderer
        @notification_gate = notification_gate
        @current_reply = current_reply
      end

      # A voluntary reply can use an existing channel binding only. Never
      # select a destination from a partner score or an intent payload.
      def bound_reply?(output_frame:, **)
        return false unless @notification_gate && @current_reply && output_frame.in_reply_to
        return false unless output_frame.metadata[:identity]
        return false if @notification_gate.delay_queue.reserved?(frame: output_frame)
        return false unless output_frame.metadata[:conversation_id]
        return false if refusal(frame: output_frame)

        @channel_registry.adapter_for(output_frame.channel_id)&.started? == true
      end

      def route(frame = nil, output_frame: frame, queue_delay: true, **)
        log.debug("Output route frame=#{output_frame.id} channel=#{output_frame.channel_id} queue_delay=#{queue_delay}",
                  conv_id: output_frame.metadata[:conversation_id], exchange_id: output_frame.metadata[:exchange_id])
        failure = refusal(frame: output_frame)
        return withheld(failure, frame: output_frame) if failure
        return deliver(frame: output_frame) unless @notification_gate

        evaluate = @notification_gate.method(:evaluate)
        named = Legion::Gaia::ChannelAdapter.keyword_argument?(callable: evaluate, name: :frame)
        decision = named ? evaluate.call(frame: output_frame) : evaluate.call(output_frame)
        return withheld(:delayed, frame: output_frame) if decision == :delay && !queue_delay
        return defer(frame: output_frame) if decision == :delay
        unless @notification_gate.delay_queue.reserve(frame: output_frame)
          return withheld(:duplicate, frame: output_frame)
        end
        return withheld(decision, frame: output_frame) if decision && decision != :deliver

        deliver(frame: output_frame)
      end

      def process_delayed(**)
        return [] unless @notification_gate

        @notification_gate.process_delayed(current_reply: @current_reply) do |frame, entry, decision|
          result = decision == :deliver ? deliver(frame: frame, entry: entry) : withheld(decision, frame: frame)
          result.merge(frame_id: frame.id)
        rescue IOError, SystemCallError, Timeout::Error => e
          # A failed adapter may already have sent the message. Never retry
          # an uncertain delivery or discard other owners' untouched replies.
          handle_exception(e, level: :warn, operation: :deliver_delayed_reply,
                              conversation_id: frame.metadata[:conversation_id],
                              exchange_id: frame.metadata[:exchange_id])
          withheld(:unconfirmed_delivery, frame: frame).merge(frame_id: frame.id)
        end
      end

      def route_to(frame = nil, channel_id:, output_frame: frame, **)
        if output_frame.metadata[:identity] && channel_id != output_frame.channel_id
          return withheld(:channel_mismatch, frame: output_frame)
        end

        route(output_frame: output_frame.with(channel_id: channel_id))
      end

      private

      def defer(frame:)
        # Legacy outbound requests have no renewable grant. An immediate
        # caller cannot authorize a new destination lookup on a later tick.
        return withheld(:no_outreach_grant, frame: frame) if frame.metadata[:proactive] || frame.metadata[:target_user]

        enqueue = @notification_gate.method(:enqueue)
        named = Legion::Gaia::ChannelAdapter.keyword_argument?(callable: enqueue, name: :frame)
        reason = named ? enqueue.call(frame: frame) : enqueue.call(frame)
        withheld(reason, frame: frame).merge(pending: @notification_gate.pending_count)
      end

      def deliver(frame:, entry: nil)
        failure = refusal(frame: frame, entry: entry)
        return withheld(failure, frame: frame) if failure

        rendered = frame
        if @renderer
          render = @renderer.method(:render)
          named = Legion::Gaia::ChannelAdapter.keyword_argument?(callable: render, name: :output_frame)
          rendered = named ? render.call(output_frame: frame) : render.call(frame)
        end
        return withheld(:route_changed, frame: frame) unless same_route?(frame: frame, rendered: rendered)

        failure = refusal(frame: frame, entry: entry)
        return withheld(failure, frame: frame) if failure

        if @notification_gate
          evaluate = @notification_gate.method(:evaluate)
          named = Legion::Gaia::ChannelAdapter.keyword_argument?(callable: evaluate, name: :frame)
          decision = named ? evaluate.call(frame: rendered) : evaluate.call(rendered)
          return withheld(:withheld, frame: frame) if decision && decision != :deliver
        end

        delivery = @channel_registry.method(:deliver)
        named = Legion::Gaia::ChannelAdapter.keyword_argument?(callable: delivery, name: :output_frame)
        named ? delivery.call(output_frame: rendered) : delivery.call(rendered)
      end

      def same_route?(frame:, rendered:)
        rendered.id == frame.id && rendered.channel_id == frame.channel_id &&
          rendered.in_reply_to == frame.in_reply_to && rendered.session_continuity_id == frame.session_continuity_id &&
          rendered.metadata == frame.metadata
      end

      def refusal(frame:, entry: nil)
        return :retired if @notification_gate&.retired?
        return :expired if entry && @notification_gate.delay_queue.expired?(entry: entry)
        if (entry || frame.in_reply_to) && (frame.metadata[:proactive] || frame.metadata[:target_user])
          return :no_outreach_grant
        end

        identity = frame.metadata[:identity]
        return :bond_blocked if identity && Legion::Gaia::BondRegistry.blocked?(identity: identity)
        return :stale_reply if @current_reply && !@current_reply.call(output_frame: frame)

        nil
      end

      def withheld(reason, frame:)
        message = "Output withheld frame=#{frame.id} channel=#{frame.channel_id} reason=#{reason}"
        context = { conv_id: frame.metadata[:conversation_id], exchange_id: frame.metadata[:exchange_id] }
        if %i[duplicate delayed paused retired withheld].include?(reason)
          log.debug(message, **context)
        else
          log.warn(message, **context)
        end
        { delivered: false, reason: reason }
      end
    end
  end
end
