# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # An explanation of one saved selection, never a new recommendation.
      # Executive's citations identify the results that were known then.
      module SelectionEvidence
        include Legion::Logging::Helper

        def selection_evidence(goal:, **)
          saved = selection_record(goal: goal)
          return unless saved

          ids = saved.fetch(:outcome_ids)
          rated = recent_rated_attempts
          return unless rated

          # A check can be cited before its human rating arrives. Require both
          # receipts on the same attempt, in the visible selection window.
          cited = rated.select do |attempt|
            ids.include?(attempt[:check][:id]) && ids.include?(attempt[:benefit][:id])
          end
          return unless cited.size * 2 == ids.size && selection_sources_visible?(attempts: cited)

          selection_summary(saved: saved, attempts: cited)
        end

        private

        def selection_record(goal:)
          return unless @context[:pursuit]
          return if goal.values_at(:paused, :forget_pending, :research_withheld).any?
          return if goal.values_at(:source_status, :review_status, :research_status).include?('withheld')

          saved = @context[:pursuit][:goals].find { |row| row[:id] == goal[:id] }
          return unless saved && !saved[:redacted] && %w[human_benefit revised_after_feedback].include?(saved[:basis])

          ids = goal[:outcome_ids]
          return unless ids.is_a?(Array) && ids.any? && ids == saved[:outcome_ids]

          saved if saved[:approach] == goal[:approach]
        end

        # A compact prior grade has no current grant for external citations.
        # Leave it out without looking up any unrelated source on a read.
        def selection_sources_visible?(attempts:)
          facts = knowledge[:facts].to_h { |fact| [fact[:id], fact] }
          attempts.all? do |attempt|
            fact = facts[attempt[:need_id]]
            fact && !held?(fact[:id]) && !fact[:evidence_requirement] && !fact[:review_requirement]
          end
        end

        def selection_summary(saved:, attempts:)
          approaches = attempts.map { |attempt| attempt[:approach] }.uniq
          return unless approaches.one?

          votes = attempts.map { |attempt| attempt[:benefit][:success] }
          changed = saved[:basis] == 'revised_after_feedback'
          return if changed && (approaches.first == saved[:approach] || votes.include?(true))

          { basis: saved[:basis], reviewed_approach: approaches.first, verified_results: votes.size,
            helpful: votes.count(true), unhelpful: votes.count(false),
            latest_outcome: votes.last ? 'helpful' : 'unhelpful' }
        end
      end
    end
  end
end
