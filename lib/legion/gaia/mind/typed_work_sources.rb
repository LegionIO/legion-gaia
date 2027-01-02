# frozen_string_literal: true

module Legion
  module Gaia
    class Mind
      # Supplies an already-resolved retained source to the existing claim
      # factory. Source I/O stays outside its reservation/current/finish write.
      module TypedWorkSources
        private

        def work_subjects(operation: nil, claim: nil, **)
          binding = operation || claim
          return unless binding.is_a?(Hash)

          owner, generation, key = binding.values_at(:owner, :generation, :key)
          return unless [owner, generation, key].all?(String)

          @store.current_work?(owner: owner, generation: generation) do |state|
            context = state[:contexts].find { |row| row[:key] == key }
            goal = typed_work_goal(context: context, claim: claim)
            next unless goal

            Legion::Gaia::Mind::Partnership.new(store: @store, state: state, context: context).current_subject_reader
          end
        end

        def typed_work_goal(context:, claim:)
          return unless context

          goal_id = claim&.dig(:step, :goal_id)
          goal = Array(context.dig(:pursuit, :goals)).find do |row|
            row[:subject].is_a?(Hash) && (goal_id ? row[:id] == goal_id : row[:status] == 'active')
          end
          return unless goal
          return goal unless claim&.dig(:step, :subject)

          goal if goal[:subject] == claim.dig(:step, :subject)
        end
      end
    end
  end
end
