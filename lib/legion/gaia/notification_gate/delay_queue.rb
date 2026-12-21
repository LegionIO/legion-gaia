# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class NotificationGate
      class DelayQueue
        include Legion::Logging::Helper

        attr_reader :max_size, :max_delay

        def initialize(max_size: Legion::Settings[:gaia][:notifications][:delay_queue_max],
                       max_delay: Legion::Settings[:gaia][:notifications][:max_delay], **)
          @max_size = max_size
          @max_delay = max_delay
          @entries = []
          @mutex = Mutex.new
        end

        def enqueue(frame:, **)
          @mutex.synchronize do
            evicted = nil
            evicted = @entries.shift if @entries.size >= @max_size
            @entries << { frame: frame, queued_at: Time.now.utc, retry_count: 0 }
            evicted
          end
        end

        def requeue(frame:, queued_at:, retry_count:, **)
          @mutex.synchronize do
            evicted = nil
            evicted = @entries.shift if @entries.size >= @max_size
            @entries << { frame: frame, queued_at: queued_at, retry_count: retry_count.to_i + 1 }
            evicted
          end
        end

        def size
          @mutex.synchronize { @entries.size }
        end

        def pending
          @mutex.synchronize { @entries.dup }
        end

        def erase_identity!(identity:, **)
          return 0 if identity.to_s.empty?

          @mutex.synchronize do
            previous_size = @entries.size
            @entries.reject! { |entry| entry[:frame].metadata[:identity].to_s == identity.to_s }
            previous_size - @entries.size
          end
        end

        def drain_expired
          @mutex.synchronize do
            cutoff = Time.now.utc - @max_delay
            expired, @entries = @entries.partition { |e| e[:queued_at] < cutoff }
            expired
          end
        end

        def flush
          @mutex.synchronize do
            all = @entries.dup
            @entries.clear
            all
          end
        end

        def clear
          @mutex.synchronize { @entries.clear }
        end
      end
    end
  end
end
