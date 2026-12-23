# frozen_string_literal: true

require 'socket'
require 'timeout'
require 'legion/logging/helper'
require 'legion/gaia/proactive_delivery'

module Legion
  module Gaia
    module Proactive
      class << self
        include Legion::Logging::Helper
        include Legion::Gaia::ProactiveDelivery

        def send_message(channel_id:, content:, user_id: nil, content_type: :text, **)
          registry = Legion::Gaia.channel_registry
          unless registry
            log.error('Proactive.send_message failed error=channel_registry_not_available')
            return { error: 'channel registry not available' }
          end

          adapter = registry.adapter_for(channel_id)
          unless adapter
            log.error('Proactive.send_message failed error=no_adapter')
            return { error: "no adapter for channel: #{channel_id}" }
          end

          output = Legion::Gaia::OutputFrame.new(
            content: content,
            content_type: content_type,
            channel_id: channel_id,
            metadata: { proactive: true, target_user: user_id }
          )

          result = registry.deliver(output_frame: output)
          outcome = normalize_delivery_outcome(
            result,
            status_key: :sent,
            frame_id: output.id,
            channel_id: channel_id,
            user_id: user_id
          )
          unless delivery_success?(outcome)
            log.error("Proactive.send_message failed error=#{delivery_failure_label(outcome)}")
            return outcome
          end

          log.info('Proactive.send_message sent')
          outcome
        rescue IOError, SystemCallError, SocketError, Timeout::Error => e
          handle_exception(e, level: :error, operation: 'gaia.proactive.send_message')
          { error: :delivery_failed }
        end

        def send_to_user(user_id:, content:, channel_id: nil, content_type: :text, **)
          registry = Legion::Gaia.channel_registry
          unless registry
            log.error('Proactive.send_to_user failed error=channel_registry_not_available')
            return { error: 'channel registry not available' }
          end

          result = if channel_id
                     deliver_to_user_on_channel(
                       registry: registry,
                       user_id: user_id,
                       channel_id: channel_id,
                       content: content,
                       content_type: content_type
                     )
                   else
                     deliver_to_user_all_channels(
                       registry: registry,
                       user_id: user_id,
                       content: content,
                       content_type: content_type
                     )
                   end
          if delivery_success?(result)
            log.info('Proactive.send_to_user completed')
          else
            log.error("Proactive.send_to_user failed error=#{delivery_failure_label(result)}")
          end
          result
        rescue IOError, SystemCallError, SocketError, Timeout::Error => e
          handle_exception(e, level: :error, operation: 'gaia.proactive.send_to_user')
          { error: :delivery_failed }
        end

        def send_notification(content:, priority: :normal, channel_id: nil, user_id: nil, **)
          registry = Legion::Gaia.channel_registry
          unless registry
            log.error('Proactive.send_notification failed error=channel_registry_not_available')
            return { error: 'channel registry not available' }
          end

          output_router = Legion::Gaia.output_router
          unless output_router
            log.error('Proactive.send_notification failed error=output_router_not_available')
            return { error: 'output router not available' }
          end

          channels = channel_id ? [channel_id] : registry.active_channels
          results = {}

          channels.each do |ch|
            adapter = registry.adapter_for(ch)
            unless adapter
              results[ch] = no_adapter_result(channel_id: ch, status_key: :delivered, user_id: user_id)
              next
            end

            frame = Legion::Gaia::OutputFrame.new(
              content: content,
              channel_id: ch,
              metadata: { proactive: true, priority: priority, target_user: user_id }
            )
            results[ch] = output_router.route(output_frame: frame)
          end

          log.info("Proactive.send_notification routed channels=#{channels.size}")
          results
        rescue IOError, SystemCallError, SocketError, Timeout::Error => e
          handle_exception(e, level: :error, operation: 'gaia.proactive.send_notification')
          { error: :delivery_failed }
        end

        def start_conversation(channel_id:, user_id:, content:, **)
          registry = Legion::Gaia.channel_registry
          unless registry
            log.error('Proactive.start_conversation failed error=channel_registry_not_available')
            return { error: 'channel registry not available' }
          end

          adapter = registry.adapter_for(channel_id)
          unless adapter
            log.error('Proactive.start_conversation failed error=no_adapter')
            return { error: "no adapter for channel: #{channel_id}" }
          end

          frame = Legion::Gaia::OutputFrame.new(
            content: content,
            channel_id: channel_id,
            metadata: { proactive: true, target_user: user_id, start_conversation: true }
          )

          # Direct messages are an optional capability of channel plugins.
          result = if adapter.respond_to?(:deliver_proactive)
                     direct = adapter.method(:deliver_proactive)
                     if Legion::Gaia::ChannelAdapter.keyword_argument?(callable: direct, name: :output_frame)
                       direct.call(output_frame: frame)
                     else
                       direct.call(frame)
                     end
                   else
                     registry.deliver(output_frame: frame)
                   end
          outcome = normalize_delivery_outcome(
            result,
            status_key: :started,
            frame_id: frame.id,
            channel_id: channel_id,
            user_id: user_id
          )
          unless delivery_success?(outcome)
            log.error("Proactive.start_conversation failed error=#{delivery_failure_label(outcome)}")
            return outcome
          end
          log.info('Proactive.start_conversation started')
          outcome
        rescue IOError, SystemCallError, SocketError, Timeout::Error => e
          handle_exception(e, level: :error, operation: 'gaia.proactive.start_conversation')
          { error: :delivery_failed }
        end

        def broadcast(content:, channels: nil)
          registry = Legion::Gaia.channel_registry
          unless registry
            log.error('Proactive.broadcast failed error=channel_registry_not_available')
            return { error: 'channel registry not available' }
          end

          targets = channels || registry.active_channels
          results = {}
          targets.each do |ch|
            results[ch] = send_message(channel_id: ch, content: content)
          end
          log.info("Proactive.broadcast completed channels=#{targets.size}")
          results
        end
      end
    end
  end
end
