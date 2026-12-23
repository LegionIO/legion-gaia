# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'legion/logging/helper'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class NotificationGate
      # A queued reply keeps its original deadline and destination. Inspecting
      # one item must never reserve or remove the rest of the queue.
      class DelayQueue
        include Legion::Logging::Helper

        Snapshot = ::Data.define(:entries, :claims, :count)
        EMPTY = Snapshot.new(entries: [].freeze, claims: [].freeze, count: 0)
        private_constant :Snapshot, :EMPTY

        attr_reader :max_size, :max_delay

        def initialize(max_size: Legion::Settings[:gaia][:notifications][:delay_queue_max],
                       max_delay: Legion::Settings[:gaia][:notifications][:max_delay],
                       max_pending_per_owner: Legion::Settings[:gaia][:notifications][:max_pending_per_owner], **)
          @max_size = max_size
          @max_delay = max_delay
          @owner_limit = max_pending_per_owner || Legion::Gaia::Settings.default_notifications[:max_pending_per_owner]
          @state = Concurrent::AtomicReference.new(EMPTY)
        end

        # The original input identifies a bound reply even if a retry creates
        # a new output frame. The host bounds its input routes by the same
        # capacity and rechecks that the binding still exists before delivery.
        def reserve(frame:, **)
          key = reply_key(frame: frame)
          return !retired? unless key

          limit = Legion::Settings[:gaia][:tick][:signal_capacity]
          accepted = false
          @state.update do |state|
            return false unless state

            accepted = !claimed?(state: state, key: key)
            accepted ? claim(state: state, key: key, limit: limit, entries: state.entries) : state
          end
          accepted
        end

        def reserved?(frame:, **)
          key = reply_key(frame: frame)
          return false unless key

          state = @state.get
          !state.nil? && claimed?(state: state, key: key)
        end

        # A rejected or evicted entry is reported to its caller. The
        # original queue time follows a retry, including at the expiry edge.
        def enqueue(output = nil, frame: output, **)
          append(frame: frame, queued_at: Time.now.utc, retry_count: 0)
        end

        def requeue(entry = nil, frame: entry&.fetch(:frame), queued_at: entry&.fetch(:queued_at),
                    retry_count: entry&.fetch(:retry_count, 0), **)
          append(frame: frame, queued_at: queued_at, retry_count: retry_count.to_i + 1)
        end

        def size(**)
          @state.get&.entries&.size || 0
        end

        def pending(**)
          @state.get&.entries&.dup || []
        end

        # Remove a single item only if it still belongs to this pass. Another
        # heartbeat, erasure or shutdown may already have taken it.
        def take(entry:, **)
          @state.update do |state|
            index = state&.entries&.index { |row| row.equal?(entry) }
            return nil unless index

            remaining = state.entries.dup
            remaining.delete_at(index)
            state.with(entries: remaining.freeze)
          end
          entry
        end

        def expired?(entry:, **)
          Time.now.utc >= entry[:queued_at] + @max_delay
        end

        def erase_identity!(identity:, **)
          owner = identity.to_s
          return 0 if owner.empty?

          removed = 0
          @state.update do |state|
            return 0 unless state

            entries = state.entries.reject { |entry| entry[:key]&.first == owner }
            pages = state.claims.filter_map do |page|
              kept = page.reject { |_, key| key.first == owner }
              kept.freeze unless kept.empty?
            end
            removed = state.entries.size - entries.size
            state.with(entries: entries.freeze, claims: pages.freeze, count: pages.sum(&:size))
          end
          removed
        end

        alias erase_identity erase_identity!

        def drain_expired(**)
          cutoff = Time.now.utc - @max_delay
          expired = []
          @state.update do |state|
            return [] unless state

            expired, retained = state.entries.partition { |entry| entry[:queued_at] <= cutoff }
            return [] if expired.empty?

            state.with(entries: retained.freeze)
          end
          expired
        end

        def flush(**)
          entries = []
          @state.update do |state|
            return [] if !state || state.entries.empty?

            entries = state.entries
            state.with(entries: EMPTY.entries)
          end
          entries.dup
        end

        def clear(retire: false, **)
          @state.update { |state| EMPTY if state && !retire }
          {}
        end

        def retired?(**) = @state.get.nil?

        private

        def reply_key(frame:)
          owner = frame.metadata[:identity]
          return unless owner

          [owner, frame.channel_id, frame.in_reply_to || frame.id].map { |value| value.to_s.dup.freeze }.freeze
        end

        def claimed?(state:, key:, **)
          index = key.hash
          state.claims.reverse_each { |page| return true if page[index] == key }
          state.entries.any? { |item| item[:key] == key }
        end

        # Keep the number of pages and each page's size near the square
        # root of the configured capacity. Compare full keys on every hit.
        # A collision begins another page without evicting the older key.
        def claim(state:, key:, limit:, entries:, **)
          pages = state.claims.dup
          index = key.hash
          append = pages.last && pages.last.size < Integer.sqrt(limit) && !pages.last.key?(index)
          tail = append ? pages.pop.dup : {}
          tail[index] = key
          pages << tail.freeze
          excess = state.count + 1 - limit
          while excess.positive?
            oldest = pages.shift
            if oldest.size > excess
              retained = oldest.dup
              excess.times { retained.shift }
              pages.unshift(retained.freeze)
            end
            excess -= oldest.size
          end
          Snapshot.new(entries: entries, claims: pages.freeze, count: [state.count + 1, limit].min)
        end

        def rejected(entries:, key:, **)
          return :queue_full if @max_size.zero? || (entries.size >= @max_size && (key || entries.first[:key]))
          return unless key

          :owner_limit if entries.count { |item| item[:key]&.first == key.first } >= @owner_limit
        end

        def append(frame:, queued_at:, retry_count:)
          key = reply_key(frame: frame)
          entry = { frame: frame, queued_at: queued_at.dup.freeze, retry_count: retry_count, key: key }.compact.freeze
          return entry.merge(reason: :expired) if expired?(entry: entry)

          limit = Legion::Settings[:gaia][:tick][:signal_capacity] if key
          displaced = nil
          @state.update do |state|
            return entry.merge(reason: :retired) unless state
            return entry.merge(reason: :duplicate) if key && claimed?(state: state, key: key)

            entries = state.entries
            reason = rejected(entries: entries, key: key)
            if reason
              displaced = entry.merge(reason: reason)
              next claim(state: state, key: key, limit: limit, entries: entries) if key

              return displaced
            end

            entries = entries.dup
            displaced = entries.size >= @max_size ? entries.shift : nil
            entries << entry
            if key
              claim(state: state, key: key, limit: limit,
                    entries: entries.freeze)
            else
              state.with(entries: entries.freeze)
            end
          end
          displaced
        end
      end
    end
  end
end
