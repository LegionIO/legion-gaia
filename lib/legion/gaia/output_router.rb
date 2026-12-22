# frozen_string_literal: true

require 'timeout'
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

      def route(output_frame:, queue_delay: true, **)
        failure = refusal(frame: output_frame)
        return withheld(failure) if failure

        decision = @notification_gate&.evaluate(frame: output_frame)
        return withheld(:delayed) if decision == :delay && !queue_delay
        return defer(frame: output_frame) if decision == :delay
        if @notification_gate && !@notification_gate.delay_queue.reserve(frame: output_frame)
          return withheld(:duplicate)
        end
        return withheld(decision) if decision && decision != :deliver

        deliver(frame: output_frame)
      end

      def process_delayed(**)
        return [] unless @notification_gate

        @notification_gate.process_delayed(current_reply: @current_reply) do |frame, entry, decision|
          result = decision == :deliver ? deliver(frame: frame, entry: entry) : withheld(decision)
          result.merge(frame_id: frame.id)
        rescue IOError, SystemCallError, Timeout::Error => e
          # A failed adapter may already have sent the message. Never retry
          # an uncertain delivery or discard other owners' untouched replies.
          handle_exception(e, level: :warn, operation: :deliver_delayed_reply)
          withheld(:unconfirmed_delivery).merge(frame_id: frame.id)
        end
      end

      def route_to(output_frame:, channel_id:, **)
        return withheld(:channel_mismatch) if output_frame.metadata[:identity] && channel_id != output_frame.channel_id

        route(output_frame: output_frame.with(channel_id: channel_id))
      end

      private

      def defer(frame:)
        # Legacy outbound requests have no renewable grant. An immediate
        # caller cannot authorize a new destination lookup on a later tick.
        return withheld(:no_outreach_grant) if frame.metadata[:proactive] || frame.metadata[:target_user]

        reason = @notification_gate.enqueue(frame: frame)
        withheld(reason).merge(pending: @notification_gate.pending_count)
      end

      def deliver(frame:, entry: nil)
        failure = refusal(frame: frame, entry: entry)
        return withheld(failure) if failure

        rendered = @renderer ? @renderer.render(output_frame: frame) : frame
        return withheld(:route_changed) unless same_route?(frame: frame, rendered: rendered)

        failure = refusal(frame: frame, entry: entry)
        return withheld(failure) if failure

        decision = @notification_gate&.evaluate(frame: rendered)
        return withheld(:withheld) if decision && decision != :deliver

        @channel_registry.deliver(output_frame: rendered)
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

      def withheld(reason)
        { delivered: false, reason: reason }
      end
    end
  end
end
