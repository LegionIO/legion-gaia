# frozen_string_literal: true

require 'concurrent/map'
require 'legion/gaia/channel_adapter'
require 'legion/logging/helper'

module Legion
  module Gaia
    class ChannelRegistry
      include Legion::Logging::Helper

      def initialize
        @adapters = Concurrent::Map.new
      end

      def register(plugin = nil, adapter: plugin, **)
        channel = adapter.channel_id
        @adapters[channel] = adapter
        log.info("Channel registered channel=#{channel} adapter=#{adapter.class}")
        adapter
      end

      def unregister(channel_id)
        removed = @adapters.delete(channel_id)
        removed&.stop
        log.info("Channel unregistered channel=#{channel_id}") if removed
        removed
      end

      def adapter_for(channel_id)
        @adapters[channel_id]
      end

      def active_channels
        @adapters.keys
      end

      def active_adapters
        @adapters.values.select(&:started?)
      end

      def size
        @adapters.size
      end

      def deliver(frame = nil, output_frame: frame, **)
        started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
        channel = output_frame.channel_id
        context = { conv_id: output_frame.metadata[:conversation_id], exchange_id: output_frame.metadata[:exchange_id] }
        log.debug("Channel dispatch frame=#{output_frame.id} channel=#{channel}", **context)
        adapter = adapter_for(channel)
        unless adapter&.started?
          reason = adapter ? :adapter_stopped : :no_adapter
          log.warn("Channel dispatch rejected channel=#{channel} reason=#{reason}", **context)
          return { delivered: false, reason: reason, channel_id: channel }
        end

        result = deliver_to_adapter(adapter, output_frame)
        delivery = normalize_delivery_result(result: result, channel_id: channel)
        elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started
        details = "frame=#{output_frame.id} channel=#{channel} duration_ms=#{elapsed.round(3)}"
        if delivery[:delivered]
          log.info("Channel delivery confirmed #{details}", **context)
        else
          reason = delivery[:reason] || delivery[:error]
          log.warn("Channel delivery unconfirmed #{details} reason=#{reason}", **context)
        end
        delivery
      end

      def start_all
        @adapters.each_pair.to_h.each_value(&:start)
      end

      def stop_all
        @adapters.each_pair.to_h.each_value(&:stop)
      end

      private

      def deliver_to_adapter(adapter, output_frame)
        # Proactive direct messages are an optional channel plugin capability.
        if output_frame.metadata[:proactive] && adapter.respond_to?(:deliver_proactive)
          direct = adapter.method(:deliver_proactive)
          if Legion::Gaia::ChannelAdapter.keyword_argument?(callable: direct, name: :output_frame)
            return direct.call(output_frame: output_frame)
          end

          return direct.call(output_frame)
        end

        translate = adapter.method(:translate_outbound)
        rendered = if Legion::Gaia::ChannelAdapter.keyword_argument?(callable: translate, name: :output_frame)
                     translate.call(output_frame: output_frame)
                   else
                     translate.call(output_frame)
                   end
        delivery = adapter.method(:deliver)
        target = {}
        conversation_id = output_frame.metadata[:conversation_id]
        if output_frame.channel_id.to_s == 'teams'
          tenant_id = output_frame.metadata[:tenant_id]
          return { error: :no_target_conversation } if conversation_id.to_s.empty?
          return { error: :no_target_tenant } if tenant_id.to_s.empty?

          target = { conversation_id: conversation_id, tenant_id: tenant_id }
        elsif conversation_id && Legion::Gaia::ChannelAdapter.keyword_argument?(callable: delivery,
                                                                                name: :conversation_id)
          target[:conversation_id] = conversation_id
        end

        if Legion::Gaia::ChannelAdapter.keyword_argument?(callable: delivery, name: :rendered_content)
          return delivery.call(rendered_content: rendered, **target)
        end

        delivery.call(rendered, **target)
      end

      # A router may consume its single-use reply only after the adapter
      # confirms delivery. The CLI acknowledges by returning the buffered text.
      def normalize_delivery_result(result:, channel_id:)
        if result == true || (channel_id.to_s == 'cli' && result.is_a?(String))
          return { delivered: true, channel_id: channel_id }
        end

        unless result.is_a?(Hash)
          reason = result == false ? :adapter_returned_false : :unconfirmed_delivery
          return { delivered: false, reason: reason, channel_id: channel_id }
        end

        normalized = result.except(:result, :body, :message)
        normalized[:channel_id] ||= channel_id
        normalized[:delivered] = delivery_confirmed?(result: result)
        unless normalized[:delivered]
          normalized[:success] = false if normalized.key?(:success)
          normalized[:reason] ||= :unconfirmed_delivery unless normalized[:error]
        end
        normalized
      end

      def delivery_confirmed?(result:)
        return false if result[:error]

        flags = result.slice(:delivered, :success, :ok, :sent)
        return false unless flags.values.all?(true)
        return /\A2\d{2}\z/.match?(result[:status].to_s) if result.key?(:status)

        !flags.empty?
      end
    end
  end
end
