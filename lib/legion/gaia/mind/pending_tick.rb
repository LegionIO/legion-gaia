# frozen_string_literal: true

require 'legion/gaia/settings'
require 'legion/gaia/mind/interaction_trace'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # A sensory signal can be evicted or lost during shutdown. Save only
      # measurements made at admission. A recovered observation never fabricates
      # an emotional evaluation, a conversation, a dream clock or a phase.
      module PendingTick
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::InteractionTrace
        extend Legion::Logging::Helper

        def self.valid?(state:, **)
          return true unless state.key?(:pending_ticks)

          rows = state[:pending_ticks]
          return false unless rows.is_a?(Array) && rows.size <= Legion::Gaia::Settings::MIND_RECORD_LIMIT

          keys = state.fetch(:contexts).map { |row| row[:key] }
          return false unless rows.all? { |row| valid_row?(row: row, keys: keys, generation: state[:generation]) }
          return false unless rows.each_cons(2).all? { |left, right| left[:revision] < right[:revision] }
          return false if rows.any? && rows.last[:revision] > state.fetch(:observations)

          rows.uniq { |row| row[:event] }.size == rows.size
        end

        def self.valid_row?(row:, keys:, generation:, **)
          fields = %i[context_key event generation measurements received_at revision stage]
          return false unless row.is_a?(Hash) && (row.keys - [:trace]).sort == fields
          return false unless valid_stage?(row: row)
          return false unless row[:event].is_a?(String) && row[:event].match?(/\A[0-9a-f]{64}\z/)
          return false unless row[:generation] == generation && keys.include?(row[:context_key])
          return false unless row[:revision].is_a?(Integer) && row[:revision].positive?

          valid_sample?(values: row[:measurements], received_at: row[:received_at])
        end
        private_class_method :valid_row?

        def self.valid_stage?(row:)
          return row[:stage] == 'sampled' unless row.key?(:trace)

          %w[sampled measured].include?(row[:stage]) && row[:received_at].is_a?(Integer) &&
            Legion::Gaia::Mind::InteractionTrace.valid?(row: row)
        end
        private_class_method :valid_stage?

        def self.valid_sample?(values:, received_at:, **)
          return false unless values.is_a?(Hash) && !values.empty?
          return false unless (values.keys - %i[temporal_patterns vocabulary_patterns]).empty?

          if values.key?(:temporal_patterns)
            return false unless received_at.is_a?(Integer) && received_at >= 0

            expected = (received_at.div(3600) % 24).fdiv(24)
            return false unless values[:temporal_patterns].is_a?(Float) &&
                                (values[:temporal_patterns] - expected).abs <= Float::EPSILON
          elsif !received_at.nil?
            return false
          end

          values.values.all? { |number| number.is_a?(Float) && number.finite? && number.between?(0, 1) }
        end
        private_class_method :valid_sample?

        def measurement_scan_due?(**)
          @measurement_wake.true? || !@measurement_scan_complete ||
            (!@trace_retry_at.nil? && Time.now.to_i >= @trace_retry_at)
        end

        # Quiet heartbeats visit at most one owner, by the existing indexed
        # key. A completed pass stays asleep until another admission. Opaque
        # owners need no reversible address or prior Apollo tracker flush.
        def recover_measurement(**)
          return unless measurement_scan_due? && recovery_active?

          # Only the heartbeat advances the cursor. Consume committed admissions
          # before the query so a new wake survives even an empty result.
          @measurement_rescan = true if @measurement_wake.make_false && @measurement_cursor
          if @trace_retry_at && Time.now.to_i >= @trace_retry_at
            @measurement_rescan = true if @measurement_cursor
            @trace_retry_at = nil
          end
          @measurement_scan_complete = false
          owner = @store.next_measurement_owner(after: @measurement_cursor)
          unless owner
            @measurement_cursor = nil
            @measurement_scan_complete = !@measurement_rescan
            @measurement_rescan = false
            log.debug { "[gaia] action=recover_measurement scan_complete=#{@measurement_scan_complete}" }
            return
          end

          recover_owner!(owner: owner)
          @measurement_cursor = owner[:owner]
          nil
        rescue Legion::Gaia::Mind::Store::InvalidSnapshot => e
          @measurement_cursor = owner[:owner] if owner
          handle_exception(e, level: :warn, operation: :recover_measurement)
        end

        private

        def recovery_active?
          @measurement_owner && Legion::Gaia.started? && Legion::Gaia.mind.equal?(self) &&
            Legion::Gaia.sensory_buffer&.empty? &&
            Legion::Gaia.current_mind_store?(store: @store) && Legion::Gaia::BondRegistry.lifecycle_ready? &&
            Legion::Gaia.private_capability?(capability: :read) &&
            Legion::Gaia.private_capability?(capability: :learn)
        end

        def recover_owner!(owner:)
          return unless @measurement_owner.call(owner: owner[:owner])
          return unless @store.current_work?(**owner) { |state| state[:pending_ticks]&.any? }

          started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)
          measured = resumed = nil
          result = @store.finish_work(**owner) do |state|
            next unless state[:pending_ticks]&.any? && recovery_active? && @measurement_owner.call(owner: owner[:owner])

            measured = consume_oldest!(state: state)
            @measurement_rescan = true if next_sample(state: state)
            resumed = retry_contact!(state: state)
            measured || resumed
          end
          if result
            elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - started
            message = "[gaia] action=recover_measurement sample=#{measured || :none} trace=#{resumed || :none} " \
                      "duration_ms=#{elapsed}"
            resumed == :deferred ? log.warn(message) : log.info(message)
          end
          result
        end

        def stage_measurement!(state:, identity:, token:, content:, context_key:, changed:, metadata:, **)
          discard_measurements!(state: state, context_key: context_key) if changed
          received_at = metadata[:received_at]
          sample = features({ value: content, received_at: received_at }, {})
          return :no_measurement if sample.empty?

          row = sampled_turn(state: state, token: token, sample: sample, context_key: context_key, metadata: metadata)
          rows = state[:pending_ticks] ||= []
          limit = Legion::Settings[:gaia][:learning][:context][:pending_measurements]
          # Lowering a limit cannot destroy work accepted under an earlier
          # policy. Apply the oldest samples before making space for this one.
          while rows.size >= limit
            next if consume_oldest!(state: state)

            apply_sample!(state: state, context_key: context_key, measurements: sample)
            return immediate_contact!(state: state, row: row, identity: identity, metadata: metadata)
          end
          rows << row
          row[:trace] ? :pending : :unavailable
        end

        def sampled_turn(state:, token:, sample:, context_key:, metadata:)
          received_at = metadata[:received_at]
          row = { event: token, generation: state.fetch(:generation), context_key: context_key,
                  stage: 'sampled', revision: state.fetch(:observations), measurements: sample,
                  received_at: received_at.is_a?(Time) ? received_at.to_i : nil }
          if @registry && row[:received_at]
            trace = Legion::Gaia::Mind::InteractionTrace.descriptor(metadata: metadata)
            row[:trace] = trace if trace
          end
          row
        end

        def consume_oldest!(state:, **)
          row = next_sample(state: state)
          return unless row

          apply_sample!(state: state, context_key: row.fetch(:context_key), measurements: row.fetch(:measurements))
          measured!(state: state, row: row)
          :measured
        end

        def next_sample(state:)
          state.fetch(:pending_ticks, []).find { |row| row[:stage] == 'sampled' }
        end

        def apply_sample!(state:, context_key:, measurements:)
          profile = Legion::Gaia::Mind::Experience.new(store: @store, state: state, key: context_key)
          profile.learn_tick(results: {}, measurements: measurements)
        end

        def measured!(state:, row:)
          row[:stage] = 'measured'
          state.fetch(:pending_ticks).delete(row) unless row[:trace]
        end

        def discard_measurements!(state:, context_key:, **)
          state[:pending_ticks]&.reject! { |row| row[:context_key] == context_key }
        end

        def live_measurements(state:, turn:, human:, results:, consume: false, **)
          return if state[:generation] != turn[:generation]

          rows = state.fetch(:pending_ticks, [])
          pending = rows.find { |row| row[:event] == turn[:input_id] && row[:context_key] == turn[:key] }
          # The fingerprint is order-sensitive. If an older signal was lost,
          # measure it in its own scope first and leave this sample queued.
          # A live phase can still contribute its own independent affect.
          values = features(human, results)
          return values.slice(:emotional_response) unless pending && pending[:stage] == 'sampled'

          unless pending.equal?(next_sample(state: state))
            consume_oldest!(state: state) if consume
            return values.slice(:emotional_response)
          end

          measured!(state: state, row: pending) if consume
          values.slice(:temporal_patterns, :emotional_response).merge(pending.fetch(:measurements))
        end
      end
    end
  end
end
