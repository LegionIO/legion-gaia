# frozen_string_literal: true

module Legion
  module Gaia
    class Mind
      # Public owner facade for a content-free retained-question status read.
      module QuestionStatusInterface
        def retained_question_status(identity:, question_id:, project: nil, **)
          with_mind(identity, { available: false }) do |active|
            active.retained_question_status(identity:, question_id:, project:)
          end
        end
      end
    end
  end
end
