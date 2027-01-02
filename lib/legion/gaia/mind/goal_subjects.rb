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

        # Executive receives only its established three-field projection. This
        # process-local reader keeps the corresponding current-source revision
        # for GAIA plan checks without reading a source inside a writer.
        class SubjectReader
          def initialize(subjects:, details:)
            @subjects = subjects.freeze
            @details = details.freeze
          end

          def call(**) = @subjects

          def detail(source:, **) = @details[source]
        end

        def current_subjects(**)
          current_subject_reader&.call
        end
        public :current_subjects

        def current_subject_reader(known_only: false, **)
          rows = Legion::Gaia::Mind::RetainedQuestion.rows(context: @context)
          subjects = []
          details = {}
          unavailable = false
          rows.each do |row|
            current = current_question(source: row[:source])
            if current[:status] == :current
              next if known_only && current[:support] != :known

              subject = question_subject(row: row, current: current)
              next unless subject

              subjects << subject.slice(:subject, :question, :priority).freeze
              details[subject[:subject]] = subject
            elsif current[:reason] == :source_unavailable && adopted_subject?(source: row[:source])
              unavailable = true
            end
          end
          return nil if unavailable

          subjects = subjects.first(32).freeze
          details.select! { |source, _| subjects.any? { |subject| subject[:subject] == source } }
          SubjectReader.new(subjects: subjects, details: details)
        end
        public :current_subject_reader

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

          { subject: source, question: question.dup.freeze, priority: priority,
            revision: current[:revision].dup.freeze }.freeze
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
