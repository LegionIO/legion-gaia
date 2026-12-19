# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    class SensoryBuffer
      include Legion::Logging::Helper

      MAX_BUFFER_SIZE = 1000

      def initialize
        @mutex = Mutex.new
        @buffer = []
      end

      def push(signal:, **)
        @mutex.synchronize do
          @buffer.shift if @buffer.size >= MAX_BUFFER_SIZE
          @buffer << normalize_signal(signal)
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
      def drain_scope(**)
        @mutex.synchronize do
          return [] if @buffer.empty?

          scope = exchange_scope(@buffer.first)
          return @buffer.shift(1) if scope.last.to_s.strip.empty?

          count = @buffer.index { |signal| exchange_scope(signal) != scope } || @buffer.size
          @buffer.shift(count)
        end
      end

      def erase_identity!(identity:, **)
        return 0 if identity.to_s.empty?

        @mutex.synchronize do
          previous_size = @buffer.size
          @buffer.reject! { |signal| (signal[:identity] || signal[:principal_id]).to_s == identity.to_s }
          previous_size - @buffer.size
        end
      end

      def size
        @mutex.synchronize { @buffer.size }
      end

      def empty?
        @mutex.synchronize { @buffer.empty? }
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
