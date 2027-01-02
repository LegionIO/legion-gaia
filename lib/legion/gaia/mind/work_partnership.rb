# frozen_string_literal: true

module Legion
  module Gaia
    class Mind
      # Builds the short-lived claim view with only readers prepared by its
      # owning boundary.
      module WorkPartnership
        WORK_REQUIREMENTS = %i[research_need technical_question technical_target technical_revision
                               verification verification_revision].freeze

        private

        def work_partnership(store:, state:, context:, references: method(:references_for), subjects: nil, **)
          Legion::Gaia::Mind::Partnership.new(store: store, state: state, context: context,
                                              references: references, subjects: subjects)
        end
      end
    end
  end
end
