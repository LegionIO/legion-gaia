# frozen_string_literal: true

require 'digest/sha2'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # A completed native occurrence is attribution, never a transcript,
      # an independent witness or permission to repeat its method.
      module InquiryRecord
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        FIELDS = %i[run_id turn request_id question_digest seed_digest seed_origins].freeze

        def self.from_result(result:, question:, turn:, seed:, seed_origins:, **)
          text = Legion::Gaia::Mind::RetainedQuestion
          return unless text.text?(text: question) && text.text?(text: seed) && origins?(origins: seed_origins)
          return unless result.is_a?(Hash) && result[:success] == true && result[:status].to_s == 'completed'
          return unless result[:fleet] == false && !result[:continue] && !result[:error]
          return unless opaque?(value: result[:run_id], limit: 256)

          dispatch = occurrence(result: result, turn: turn, question: question)
          return unless dispatch

          { run_id: result[:run_id], turn: turn, request_id: dispatch[:request_id],
            question_digest: Digest::SHA256.hexdigest(question), seed_digest: Digest::SHA256.hexdigest(seed),
            seed_origins: seed_origins.map(&:dup) }
        end

        def self.occurrence(result:, turn:, question:, **)
          return unless completed_transcript?(result:)

          transcript, dispatches = result.values_at(:transcript, :dispatches)
          return unless turn.is_a?(Integer) && turn.between?(1, transcript.size)

          row = transcript[turn - 1]
          return unless row.is_a?(Hash) && row[:index] == turn - 1
          unless Legion::Gaia::Mind::RetainedQuestion.text?(text: row[:content]) && row[:content].include?(question)
            return
          end

          matches = dispatches.select { |item| item.is_a?(Hash) && item[:turn] == turn }
          return unless matches.one?

          dispatch = matches.first
          return unless opaque?(value: dispatch[:request_id], limit: 256)
          return unless dispatch[:seat].to_s == row[:producer].to_s && !dispatch[:seat].to_s.empty?

          dispatch
        end

        def self.completed_transcript?(result:, **)
          transcript, dispatches = result.values_at(:transcript, :dispatches)
          transcript.is_a?(Array) && dispatches.is_a?(Array) && result[:turns].is_a?(Integer) &&
            result[:turns] == transcript.size && transcript.size == dispatches.size
        end

        def self.valid?(record:, question:, **)
          return false unless record.is_a?(Hash) && record.keys.sort == FIELDS.sort
          return false unless opaque?(value: record[:run_id],
                                      limit: 256) && opaque?(
                                        value: record[:request_id], limit: 256
                                      )
          return false unless record[:turn].is_a?(Integer) && record[:turn].between?(1, (2**63) - 1)
          return false unless record[:question_digest] == Digest::SHA256.hexdigest(question)
          return false unless Legion::Gaia::Mind::RetainedQuestion.digest?(value: record[:seed_digest])

          origins?(origins: record[:seed_origins])
        end

        def self.origins?(origins:, **)
          return false unless origins.is_a?(Array) && origins.size <= 6 && origins.uniq == origins

          origins.all? do |origin|
            origin.is_a?(Array) && origin.size == 3 && origin.zip([64, 320, 320]).all? do |value, limit|
              opaque?(value: value, limit: limit)
            end
          end
        end

        def self.opaque?(value:, limit:, **)
          value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
            value.bytesize.between?(1, limit) && !value.strip.empty? && !value.match?(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/)
        end
      end
    end
  end
end
