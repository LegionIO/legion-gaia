# frozen_string_literal: true

require 'legion/gaia/mind/retained_question'

module Legion
  module Gaia
    class Mind
      # Keeps the ordinary operation revision sensitive to a retained source
      # only when that source is actually present in the owner context.
      module GoalJobRevision
        def revision(store:, state:, context:, **)
          evidence = context.slice(:pending, :pending_release_check, :agenda, :pursuit, :work_due, :work_epoch,
                                   :knowledge, :preferences, :pending_removals, :suspended_removals, :reference_epoch)
          questions = Legion::Gaia::Mind::RetainedQuestion.rows(context: context).map do |row|
            row.slice(:source, :question, :revision)
          end
          parts = [state[:history_epoch], evidence]
          parts << questions unless questions.empty?
          store.digest(parts: parts)
        end

        def retry_at(store:, state:, context:, now:, **)
          rejected = context[:goal_retry_revision]
          return unless rejected && context.dig(:goal_operation, :status) == 'rejected'
          return unless rejected == revision(store: store, state: state, context: context)

          policy = Legion::Settings[:extensions][:agentic][:executive][:goal_management]
          Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::GoalValidation.validate!(values: policy)
          due = context[:goal_operation][:at] + policy[:retry_seconds]
          due if due > now
        end
      end
    end
  end
end
