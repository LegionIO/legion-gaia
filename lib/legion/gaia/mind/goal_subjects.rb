# frozen_string_literal: true

require 'legion/extensions/agentic/executive/goal_management/helpers/pursuit_preferences'
require 'legion/extensions/agentic/executive/volition/helpers/intention'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Project only current retained questions into Executive's exact typed
      # subject contract. The caller resolves source rows before entering its
      # owner transaction and supplies this projection as process-local input.
      module GoalSubjects
        include Legion::Logging::Helper

        def current_subjects(**)
          rows = Legion::Gaia::Mind::RetainedQuestion.rows(context: @context)
          subjects = []
          unavailable = false
          rows.each do |row|
            current = current_question(source: row[:source])
            if current[:status] == :current
              subject = question_subject(row: row, current: current)
              subjects << subject if subject
            elsif current[:reason] == :source_unavailable && adopted_subject?(source: row[:source])
              unavailable = true
            end
          end
          return nil if unavailable

          subjects.first(32)
        end
        public :current_subjects

        private

        def question_subject(row:, current:, **)
          source = Legion::Extensions::Agentic::Executive::Volition::Helpers::Intention.copy_source(
            source: current[:source]
          )
          question = current[:question]
          priority = row[:score]
          return unless source && Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::PursuitPreferences.safe?(
            text: question, max_bytes: 320
          )
          return unless priority.is_a?(Numeric) && priority.finite? && priority.between?(0, 1)

          { subject: source, question: question.dup.freeze, priority: priority }
        end

        def adopted_subject?(source:, **)
          Array(@context.dig(:pursuit, :goals)).concat(Array(@context.dig(:pursuit, :graded))).any? do |goal|
            goal[:subject] == source
          end
        end
      end
    end
  end
end
