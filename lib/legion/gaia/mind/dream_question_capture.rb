# frozen_string_literal: true

require 'digest/sha2'
require 'legion/extensions/agentic/language/helpers/dream'
require 'legion/extensions/agentic/learning/curiosity/helpers/wonder'
require 'legion/gaia/mind/retained_question'

module Legion
  module Gaia
    class Mind
      # An accepted private Dream inquiry may become a local wonder. It is not
      # a WMI result or a human claim, and its capture stays in the review's
      # existing owner transaction.
      module DreamQuestionCapture
        private

        def dream_question_capture(identity:, state:, profile:, dream:, entry:, receipt:)
          # A reviewed hypothesis inquiry already has its own source-bound
          # lifecycle. A second anonymous wonder would outlive its withdrawal.
          return if receipt[:inquiry]

          question = admitted_dream_question(entry: entry)
          return unless question

          runner = @registry&.curiosity_for(identity: identity, context_key: profile.context[:key],
                                            generation: state[:generation])
          return unless runner

          wonder = dream_wonder(runner: runner, question: question)
          return unless wonder

          { wonder: wonder, captured_event: dream_question_event(profile: profile, dream: dream, question: question) }
        end

        def retain_dream_question!(state:, context:, capture:)
          return unless capture
          return if Legion::Gaia::Mind::RetainedQuestion.rows(context: context).any? do |row|
            row[:captured_event] == capture[:captured_event]
          end

          retain_question!(state: state, context: context, wonder: capture[:wonder],
                           captured_event: capture[:captured_event])
        end

        def admitted_dream_question(entry:)
          inquiry = entry[:inquiry]
          if Legion::Extensions::Agentic::Language::Helpers::Dream.valid_inquiry?(inquiry: inquiry)
            return inquiry[:question]
          end

          narrative_questions(entry: entry).then { |questions| questions.first if questions.one? }
        end

        def narrative_questions(entry:)
          narrative = entry[:narrative]
          return [] unless eligible_narration?(text: narrative)

          grounding = Legion::Extensions::Agentic::Language::PartnerInsights::Grounding
          narrative.split(/(?<=[?？])/, 8).select do |sentence|
            sentence == sentence.strip && grounding.inquiry_question?(text: sentence)
          end
        end

        def dream_wonder(runner:, question:)
          raw = runner.generate_wonder(question: question, gap_type: :unknown, source_trace_ids: [])
          return unless raw.is_a?(Hash) && raw[:question] == question

          score = Legion::Extensions::Agentic::Learning::Curiosity::Helpers::Wonder.score(raw).round(3)
          raw.slice(:wonder_id, :question, :domain, :source_trace_ids).merge(score: score)
        end

        def dream_question_event(profile:, dream:, question:)
          @store.digest(parts: ['dream_question', profile.context[:key], nil, dream[:revision],
                                Digest::SHA256.hexdigest(question)])
        end
      end
    end
  end
end
