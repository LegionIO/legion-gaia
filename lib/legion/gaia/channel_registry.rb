# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    class ChannelRegistry
      include Legion::Logging::Helper

      def initialize
        @adapters = {}
        @mutex = Mutex.new
      end

      def register(adapter:, **)
        @mutex.synchronize do
          @adapters[adapter.channel_id] = adapter
        end
      end

      def unregister(channel_id)
        @mutex.synchronize do
          adapter = @adapters.delete(channel_id)
          adapter&.stop
          adapter
        end
      end

      def adapter_for(channel_id)
        @mutex.synchronize { @adapters[channel_id] }
      end

      def active_channels
        @mutex.synchronize { @adapters.keys }
      end

      def active_adapters
        @mutex.synchronize { @adapters.values.select(&:started?) }
      end

      def size
        @mutex.synchronize { @adapters.size }
      end

      def deliver(output_frame:, **)
        adapter = adapter_for(output_frame.channel_id)
        return { delivered: false, reason: :no_adapter, channel_id: output_frame.channel_id } unless adapter
        unless adapter.started?
          return { delivered: false, reason: :adapter_stopped, channel_id: output_frame.channel_id }
        end

        # Proactive direct messages are an optional channel plugin capability.
        if output_frame.metadata[:proactive] && adapter.respond_to?(:deliver_proactive)
          result = adapter.deliver_proactive(output_frame: output_frame)
          return normalize_delivery_result(result: result, channel_id: output_frame.channel_id)
        end

        rendered = adapter.translate_outbound(output_frame: output_frame)
        result = deliver_to_adapter(adapter, rendered, output_frame)
        normalize_delivery_result(result: result, channel_id: output_frame.channel_id)
      end

      def start_all
        @mutex.synchronize { @adapters.each_value(&:start) }
      end

      def stop_all
        @mutex.synchronize { @adapters.each_value(&:stop) }
      end

      private

      def deliver_to_adapter(adapter, rendered, output_frame)
        conversation_id = output_frame.metadata[:conversation_id]
        if output_frame.channel_id.to_s == 'teams'
          tenant_id = output_frame.metadata[:tenant_id]
          return { error: :no_target_conversation } if conversation_id.to_s.empty?
          return { error: :no_target_tenant } if tenant_id.to_s.empty?

          return adapter.deliver(rendered_content: rendered, conversation_id: conversation_id, tenant_id: tenant_id)
        end

        return adapter.deliver(rendered_content: rendered, conversation_id: conversation_id) if conversation_id

        adapter.deliver(rendered_content: rendered)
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
