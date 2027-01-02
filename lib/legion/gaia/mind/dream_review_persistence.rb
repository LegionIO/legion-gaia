# frozen_string_literal: true

module Legion
  module Gaia
    class Mind
      # The accepted review and its optional local question share the same
      # existing owner transaction.
      module DreamReviewPersistence
        private

        def persist_review!(state:, context:, clock:, receipt:, proposal:, capture:)
          row = scheduled_projects(state: state).find { |item| item[:context_key] == context[:key] }
          return { recorded: false } unless row && row[:clock][:last_signal_at] == clock[:last_signal_at]
          return { recorded: false } unless clock[:last_dream_completed_at]

          row[:clock] = clock
          row.delete(:settled)
          row[:settled] = receipt[:settled] if receipt[:settled]
          fields = Legion::Gaia::Mind::DreamReview::REVIEW_FIELDS +
                   Legion::Gaia::Mind::DreamReview::OPTIONAL_REVIEW_FIELDS
          entry = receipt.slice(*fields)
          entry[:at] = clock[:last_dream_completed_at]
          reviews = append_review!(state: state, context: context, entry: entry, narrative: receipt[:narrative],
                                   inquiry: receipt[:inquiry])
          retain_dream_question!(state: state, context: context, capture: capture) if reviews.last == entry
          if proposal
            return { recorded: false } unless reviews.last == entry

            context[:pending_release_check] = proposal
            context[:pending] = true
          end
          { recorded: true }
        end
      end
    end
  end
end
