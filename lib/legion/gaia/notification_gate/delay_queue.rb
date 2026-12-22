# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class NotificationGate
      # A queued reply keeps its original deadline and destination. Inspecting
      # one item must never reserve or remove the rest of the queue.
      class DelayQueue
        include Legion::Logging::Helper

        attr_reader :max_size, :max_delay

        def initialize(max_size: Legion::Settings[:gaia][:notifications][:delay_queue_max],
                       max_delay: Legion::Settings[:gaia][:notifications][:max_delay],
                       max_pending_per_owner: Legion::Settings[:gaia][:notifications][:max_pending_per_owner], **)
          @max_size = max_size
          @max_delay = max_delay
          @owner_limit = max_pending_per_owner || Legion::Gaia::Settings.default_notifications[:max_pending_per_owner]
          @entries = []
          @replies = {}
          @mutex = Mutex.new
        end

        # The original input identifies a bound reply even if a retry creates
        # a new output frame. The host bounds its input routes by the same
        # capacity and rechecks that the binding still exists before delivery.
        def reserve(frame:, **)
          key = reply_key(frame: frame)
          return true unless key

          @mutex.synchronize { claim?(key: key) }
        end

        def reserved?(frame:, **)
          key = reply_key(frame: frame)
          return false unless key

          @mutex.synchronize { @replies.key?(key) || @entries.any? { |item| item[:key] == key } }
        end

        # A rejected or evicted entry is reported to its caller. The
        # original queue time follows a retry, including at the expiry edge.
        def enqueue(frame:, **)
          append(frame: frame, queued_at: Time.now.utc, retry_count: 0)
        end

        def requeue(frame:, queued_at:, retry_count:, **)
          append(frame: frame, queued_at: queued_at, retry_count: retry_count + 1)
        end

        def size(**)
          @mutex.synchronize { @entries.size }
        end

        def pending(**)
          @mutex.synchronize { @entries.dup }
        end

        # Remove a single item only if it still belongs to this pass. Another
        # heartbeat, erasure or shutdown may already have taken it.
        def take(entry:, **)
          @mutex.synchronize do
            index = @entries.index { |row| row.equal?(entry) }
            @entries.delete_at(index) if index
          end
        end

        def expired?(entry:, **)
          Time.now.utc >= entry[:queued_at] + @max_delay
        end

        def erase_identity!(identity:, **)
          return 0 if identity.to_s.empty?

          @mutex.synchronize do
            previous_size = @entries.size
            @entries.reject! { |entry| entry[:key]&.first == identity.to_s }
            @replies.delete_if { |key, _| key.first == identity.to_s }
            previous_size - @entries.size
          end
        end

        def drain_expired(**)
          @mutex.synchronize do
            expired, @entries = @entries.partition { |entry| expired?(entry: entry) }
            expired
          end
        end

        def flush(**)
          @mutex.synchronize do
            all = @entries
            @entries = []
            all
          end
        end

        def clear(**)
          @mutex.synchronize do
            @entries.clear
            @replies.clear
          end
        end

        private

        def reply_key(frame:)
          owner = frame.metadata[:identity]
          return unless owner

          [owner, frame.channel_id, frame.in_reply_to || frame.id].map { |value| value.to_s.dup.freeze }.freeze
        end

        def claim?(key:)
          return true unless key
          return false if @replies.key?(key) || @entries.any? { |entry| entry[:key] == key }

          @replies[key] = true
          limit = Legion::Settings[:gaia][:tick][:signal_capacity]
          (@replies.size - limit).times { @replies.shift }
          true
        end

        def rejected(key:)
          return :duplicate unless claim?(key: key)
          return :queue_full if @max_size.zero? || (@entries.size >= @max_size && (key || @entries.first[:key]))
          return unless key

          :owner_limit if @entries.count { |item| item[:key]&.first == key.first } >= @owner_limit
        end

        def append(frame:, queued_at:, retry_count:)
          key = reply_key(frame: frame)
          entry = { frame: frame, queued_at: queued_at.dup.freeze, retry_count: retry_count, key: key }.compact.freeze
          @mutex.synchronize do
            return entry.merge(reason: :expired) if expired?(entry: entry)

            reason = rejected(key: key)
            return entry.merge(reason: reason) if reason

            evicted = @entries.shift if @entries.size >= @max_size
            @entries << entry
            evicted
          end
        end
      end
    end
  end
end
