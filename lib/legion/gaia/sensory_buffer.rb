# frozen_string_literal: true

require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class SensoryBuffer
      include Legion::Logging::Helper

      # Retained for hosts that use this constant to describe the hard ceiling.
      MAX_BUFFER_SIZE = Legion::Gaia::Settings::SIGNAL_CAPACITY_CEILING
      NO_SIGNAL = Object.new.freeze
      private_constant :NO_SIGNAL

      def initialize
        @mutex = Mutex.new
        @buffer = []
      end

      def push(payload = NO_SIGNAL, signal: payload, **fields)
        signal = fields if signal.equal?(NO_SIGNAL)
        limit = Legion::Settings[:gaia][:tick][:signal_capacity]
        normalized = normalize_signal(signal)
        @mutex.synchronize do
          @buffer << normalized
          @buffer.shift(@buffer.size - limit) if @buffer.size > limit
          @buffer.size
        end
      end

      def drain
        @mutex.synchronize do
          signals = @buffer.dup
          @buffer.clear
          signals
        end
      end

      # A tick has exactly one owner, conversation and exchange. Only adjacent
      # signals with that same correlation may share its decisions and receipts.
      def drain_scope(allow_private: true, **)
        @mutex.synchronize do
          return [] if @buffer.empty?

          # During a live pause keep already accepted owner turns in order
          # without preventing anonymous signals from reaching the core tick.
          index = allow_private ? 0 : @buffer.index { |signal| !signal[:identity] && !signal[:principal_id] }
          return [] unless index

          scope = exchange_scope(@buffer[index])
          return @buffer.slice!(index, 1) if scope.last.to_s.strip.empty?

          count = @buffer.drop(index).index { |signal| exchange_scope(signal) != scope } || (@buffer.size - index)
          @buffer.slice!(index, count)
        end
      end

      def erase_identity!(identity:, context_key: nil, **)
        return 0 if identity.to_s.empty?

        @mutex.synchronize do
          previous_size = @buffer.size
          @buffer.reject! do |signal|
            (signal[:identity] || signal[:principal_id]).to_s == identity.to_s &&
              (!context_key || signal[:context_key] == context_key)
          end
          previous_size - @buffer.size
        end
      end

      alias erase_identity erase_identity!

      def size
        @mutex.synchronize { @buffer.size }
      end

      def empty?
        @mutex.synchronize { @buffer.empty? }
      end

      def pending_identities(**)
        @mutex.synchronize { @buffer.filter_map { |signal| signal[:identity] || signal[:principal_id] }.uniq }
      end

      private

      def exchange_scope(signal)
        [signal[:identity] || signal[:principal_id], signal[:conversation_id] || signal[:session_continuity_id],
         signal[:exchange_id]]
      end

      def normalize_signal(signal)
        signal = signal.is_a?(Hash) ? signal.dup : { value: signal }
        %i[identity principal_id conversation_id session_continuity_id exchange_id].each do |key|
          signal[key] = signal[key].dup.freeze if signal[key].is_a?(String)
        end
        signal[:received_at] ||= Time.now.utc
        signal[:salience] ||= 0.0
        signal[:source_type] ||= :ambient
        signal
      end
    end
  end
end
