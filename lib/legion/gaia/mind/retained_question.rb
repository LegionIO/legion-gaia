# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/mind/inquiry_record'
require 'legion/gaia/mind/question_bindings'

module Legion
  module Gaia
    class Mind
      # The original source and question belong to one existing context.
      # This codec performs no source lookup or work selection.
      module RetainedQuestion
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        class << self
          def rows(context:, **)
            return context[:retained_questions] if context.key?(:retained_questions)

            context.key?(:retained_question) ? [context[:retained_question]] : []
          end

          def source?(source:, **)
            return false unless source.is_a?(Hash) && source.keys.sort == %i[domain kind source_trace_ids wonder_id]
            return false unless source[:kind] == 'wonder' && source[:domain].is_a?(String)
            return false unless [source[:wonder_id], source[:domain]].all? do |value|
              Legion::Gaia::Mind::Store.valid_id?(value: value)
            end

            ids?(ids: source[:source_trace_ids])
          end

          def question_id?(value:, **)
            value.is_a?(String) && value.ascii_only? &&
              value.match?(/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/)
          end

          def ids?(ids:, **)
            ids.is_a?(Array) && ids.size <= 100 && ids.uniq == ids &&
              ids.all? { |id| Legion::Gaia::Mind::Store.valid_id?(value: id) }
          end

          def text?(text:, **)
            text.is_a?(String) && text.valid_encoding? && (text.encoding == Encoding::UTF_8 || text.ascii_only?) &&
              !text.strip.empty?
          end

          def digest?(value:, **)
            value.is_a?(String) && value.ascii_only? && value.match?(/\A[0-9a-f]{64}\z/)
          end

          def score?(value:, **)
            (value.is_a?(Integer) || value.is_a?(Float)) && value.finite? && value.between?(0, 1)
          end

          def project(wonder:, **)
            return unless wonder.is_a?(Hash) && wonder.key?(:domain) && wonder.key?(:source_trace_ids)

            source = { kind: 'wonder', wonder_id: wonder[:wonder_id], domain: wonder[:domain].to_s,
                       source_trace_ids: wonder[:source_trace_ids] }
            score = wonder[:score]
            return unless source?(source: source) && text?(text: wonder[:question])
            return unless score?(value: score)

            { source: source.transform_values(&:dup), question: wonder[:question].dup, score: score }
          end

          def valid_context?(context:, store:, **)
            return false if context.key?(:retained_question) && context.key?(:retained_questions)

            entries = rows(context: context)
            return false unless entries.is_a?(Array) && entries.size <= 32
            return false unless entries.all? { |row| record?(row: row, store: store) }

            identities = entries.map { |row| row[:source].values_at(:kind, :wonder_id) }
            identities.uniq == identities
          end

          def record?(row:, store:, **)
            required = %i[source question score captured_event revision]
            optional = %i[considered_revision last_use inquiry request offer composition]
            return false unless row.is_a?(Hash) && (required - row.keys).empty?
            return false unless (row.keys - required - optional).empty? && source?(source: row[:source])
            return false unless text?(text: row[:question]) && digest?(value: row[:captured_event])
            return false unless digest?(value: row[:revision]) && row[:revision] == store.digest(
              parts: ['retained_question', row[:source], row[:question]]
            )

            return false unless score?(value: row[:score])
            return false if row.key?(:considered_revision) && !digest?(value: row[:considered_revision])
            return false unless Legion::Gaia::Mind::QuestionBindings.valid?(row:)

            !row.key?(:last_use) || use?(row: row[:last_use])
          end

          def use?(row:, **)
            row.is_a?(Hash) && row.keys.sort == %i[consumer event_id revision trace_ids] &&
              row[:consumer] == 'memory_audit' && digest?(value: row[:revision]) && digest?(value: row[:event_id]) &&
              ids?(ids: row[:trace_ids]) && !row[:trace_ids].empty?
          end

          def capture!(store:, context:, wonder:, captured_event:, **)
            candidate = project(wonder: wonder)
            return { retained: false, reason: :invalid_wonder } unless candidate
            return { retained: false, reason: :invalid_capture_event } unless digest?(value: captured_event)

            source = candidate[:source]
            limit = Legion::Settings[:gaia][:knowledge][:memory_audit_limit].clamp(1, 100)
            if source[:source_trace_ids].size > limit
              return { retained: false, reason: :question_source_capacity,
                       source: source }
            end

            entries = rows(context: context)
            previous = entries.find do |row|
              row[:source].values_at(:kind, :wonder_id) == source.values_at(:kind, :wonder_id)
            end
            if previous && (previous[:source] != source || previous[:question] != candidate[:question])
              return { retained: false, reason: :question_conflict, source: source }
            end

            if previous
              context.delete(:retained_question)
              context[:retained_questions] = entries
              return { retained: true, reason: :already_retained, source: source, revision: previous[:revision] }
            end
            return { retained: false, reason: :question_capacity, source: source } if entries.size >= limit.clamp(1, 32)

            revision = store.digest(parts: ['retained_question', source, candidate[:question]])
            entries += [candidate.merge(captured_event: captured_event, revision: revision)]
            context.delete(:retained_question)
            context[:retained_questions] = entries
            { retained: true, reason: :captured, source: source, revision: revision }
          end
        end
      end
    end
  end
end
