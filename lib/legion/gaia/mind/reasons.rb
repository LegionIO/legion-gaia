# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Explanations are for the verified owner. Only fixed instructions
      # from Guidance are eligible for a model request.
      module Reasons
        class << self
          include Legion::Logging::Helper

          def explain(decision:, **)
            return ['No supported priority for this task.'] unless decision[:focus]

            [focus_reason(decision), method_reason(decision)].compact
          end

          private

          def focus_reason(decision)
            goal = decision[:goal]
            case decision[:reason]
            when :current_request
              'You requested this check on the current turn.'
            when :explicit_priority
              'You set this as a standing priority.'
            when :observed_choices
              'Your repeated choices favor this approach.'
            when :prevention
              "You raised this recurring problem on #{goal[:evidence_ids].size} separate turns."
            when :inquiry
              "You asked about this next in #{goal[:evidence_ids].size} independent conversations."
            when :skill_gap
              "Earlier checks using #{goal[:method].tr('_', ' ')} repeatedly missed the observed outcome."
            end
          end

          def method_reason(decision)
            scores = decision[:scores]
            return if scores.empty?
            return 'The evidence does not distinguish a reliable method yet.' unless decision[:method]

            scores.sort_by { |key, _| key == decision[:method] ? 0 : 1 }.map do |method, score|
              count = score[:attempts]
              "#{method.tr('_', ' ').capitalize} matched #{score[:successes]} of #{count} observed outcomes."
            end.join(' ')
          end
        end
      end
    end
  end
end
