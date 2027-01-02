# frozen_string_literal: true

module Legion
  module Gaia
    class Mind
      # Read one retained-question lifecycle without disclosing its text or
      # source occurrence. The Partnership owns the structural projection.
      module QuestionStatus
        def retained_question_status(identity:, question_id:, project: nil, **)
          return { available: false, reason: :invalid_scope } unless valid_project?(project)
          return { available: false, reason: :unavailable } if @installation && !Legion::Gaia.mind.equal?(self)

          state = @store.read(identity: identity, empty: true)
          return { available: false, reason: :identity_blocked } unless state

          profile = experience(state, project)
          return { available: false, reason: :project_capacity } unless profile

          profile.partnership.question_status(question_id: question_id)
        end
      end
    end
  end
end
