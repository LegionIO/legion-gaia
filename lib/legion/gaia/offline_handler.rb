# frozen_string_literal: true

require 'timeout'
require 'legion/logging/helper'
require 'legion/gaia/output_frame'
require 'legion/gaia/settings'

module Legion
  module Gaia
    module OfflineHandler
      DEFAULT_OFFLINE_MESSAGE = 'The agent is currently offline. Your message has been queued.'

      class << self
        include Legion::Logging::Helper

        def handle_offline_delivery(frame = nil, worker_id:, input_frame: frame, **)
          queue_message(input_frame, worker_id)
          notify_sender(input_frame)
          log.info('OfflineHandler queued a frame')
          { queued: true, worker_id: worker_id }
        end

        def agent_online?(worker = nil, worker_id: worker, **)
          presence = mutex.synchronize { presence_store[worker_id] }
          return false unless presence

          (Time.now - presence[:last_seen]) < Legion::Settings[:gaia][:offline_threshold]
        end

        def record_presence(worker = nil, worker_id: worker, **)
          mutex.synchronize { presence_store[worker_id] = { last_seen: Time.now } }
          log.debug('OfflineHandler recorded presence')
        end

        def pending_count(worker = nil, worker_id: worker, **)
          mutex.synchronize { pending_store[worker_id]&.size || 0 }
        end

        def drain_pending(worker = nil, worker_id: worker, **)
          drained = mutex.synchronize { pending_store.delete(worker_id) || [] }
          log.info("OfflineHandler drained pending count=#{drained.size}") if drained.any?
          drained
        end

        def reset!(**)
          mutex.synchronize do
            @presence_store = {}
            @pending_store = {}
          end
        end

        private

        def queue_message(frame, worker_id)
          mutex.synchronize do
            pending_store[worker_id] ||= []
            pending_store[worker_id] << { frame: frame, queued_at: Time.now }
          end
        end

        def notify_sender(frame)
          registry = Legion::Gaia.channel_registry
          return unless registry
          return if frame.channel_id.to_s == 'slack' && frame.metadata[:slack_channel].to_s.empty?

          output = Legion::Gaia::OutputFrame.new(
            in_reply_to: frame.id,
            content: DEFAULT_OFFLINE_MESSAGE,
            channel_id: frame.channel_id,
            session_continuity_id: frame.session_continuity_id,
            metadata: frame.metadata.slice(:conversation_id, :tenant_id, :slack_channel, :slack_thread_ts)
          )
          result = registry.deliver(output_frame: output)
          log.info('OfflineHandler notified sender') if result[:delivered] && !result[:error]
        rescue IOError, SystemCallError, Timeout::Error => e
          handle_exception(e, level: :warn, operation: 'gaia.offline_handler.notify_sender')
          nil
        end

        def presence_store
          @presence_store ||= {}
        end

        def pending_store
          @pending_store ||= {}
        end

        def mutex
          @mutex ||= Mutex.new
        end
      end
    end
  end
end
