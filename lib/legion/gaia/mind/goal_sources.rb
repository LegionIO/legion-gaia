# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/mind/question_sources'
require 'legion/gaia/mind/goal_subjects'

module Legion
  module Gaia
    class Mind
      # The partnership owns the scoped snapshot and Executive owns the
      # source bindings. Check only the requested work.
      module GoalSources
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::QuestionSources
        include Legion::Gaia::Mind::GoalSubjects
        extend Legion::Logging::Helper

        # A failed citation check can explain a closed attempt without
        # disclosing the draft, its document labels or a model's explanation.
        def self.reason_fields(row:, **)
          reason = row[:reason].to_s
          return detail_fields(row:) if reason == 'unsupported_details'
          return {} if row[:paused] || row[:forget_pending]
          return { next_action: :retry } if source_refresh?(row:)

          if row[:requires_review] == true && %w[missing_review invalid_review].include?(reason)
            return { reason: reason.to_sym }
          end
          return {} unless row[:requires_evidence] == true && row[:verified] == false
          return {} unless row[:status] == 'blocked' && row[:stage] == 'closed'
          return {} unless %w[missing_evidence conflicting_evidence invalid_citation].include?(reason)

          { reason: reason.to_sym }
        end

        def self.source_refresh?(row:, **)
          row.values_at(:status, :stage, :source_status) == %w[ready feedback withheld] &&
            row[:requires_evidence] == true && row[:verified] == false && row[:next_action].to_s == 'retry' &&
            row.values_at(:review_status, :reason, :outcome).all?(&:nil?)
        end
        private_class_method :source_refresh?

        # Both owner views expose the same reason. A finished goal can
        # explain the omission without inviting another attempt.
        def self.detail_fields(row:, **)
          return {} unless row[:reason].to_s == 'unsupported_details' && row[:review_status] == 'withheld'
          return {} unless row[:verified] == false

          formats = Legion::Extensions::Agentic::Memory::PartnerKnowledge::APPROACHES
          return {} if row.key?(:deliverable) && !formats.include?(row[:deliverable])
          return {} if row[:source_status] == 'withheld' || row[:paused] || row[:forget_pending]
          return { reason: :unsupported_details } if row[:status] == 'completed' && row[:stage] == 'closed'
          return {} unless row[:status] == 'ready' && row[:stage] == 'feedback' && row[:next_action].to_s == 'retry'

          { reason: :unsupported_details, next_action: :retry }
        end

        # Use only the pursuit the normal projection already selected. Another
        # ready product may coexist, but it cannot share this need or receipt.
        def self.distinct_review?(pursuit:, report:, **)
          open = report[:pursuits].select { |row| %w[active ready].include?(row[:status]) }
          match, others = open.partition { |row| row[:id] == pursuit[:id] }
          return false unless match == [pursuit]
          return false if report[:selected_pursuit] && report[:selected_pursuit] != pursuit

          call = pursuit.fetch(:research).first
          others.all? do |other|
            next false unless other[:status] == 'ready' && other[:need_id] && other[:id]
            next false if other[:need_id] == pursuit[:need_id] || other[:objective] == pursuit[:objective]

            Array(other[:research]).none? { |entry| shared_observation?(entry:, call:) }
          end
        end

        def self.shared_observation?(entry:, call:, **)
          entry[:id] == call[:id] || (entry[:tool] == call[:tool] && Array(entry[:sources]).intersect?(call[:sources]))
        end
        private_class_method :shared_observation?

        # A previous verifier may have accepted a detail its own passages
        # cannot support. Never turn missing access into a negative judgment.
        def restored_check_exclusions(**)
          pending = pending_source_checks
          return [] if pending.empty?

          checks = checked_sources(goal_ids: pending.keys, detail_checks_only: true)
          prior = @context.fetch(:excluded_source_checks, [])
          pending.filter_map do |id, binding|
            case checks.dig(id, :status)
            when :unsupported_details then binding[:digest]
            when :current then nil
            else binding[:digest] if prior.include?(binding[:digest])
            end
          end.sort
        end

        # A direct grade or retry of an invalid review needs current sources.
        # Replacing stale citations instead needs a confirmed rejected batch.
        def feedback_sources(goal_id:, checklist_only: false, linked_rating: false, **)
          return {} unless @context[:pursuit]

          goal = initiative.goals.find { |row| row[:id] == goal_id }
          return {} unless feedback_check?(goal:, checklist_only:, linked_rating:)

          checked = checked_sources(goal_ids: [goal_id])[goal_id]
          return {} unless checked

          sources, status = checked.values_at(:sources, :status)
          return { unsupported_sources: sources } if status == :unsupported_details && goal[:verified]
          return { stale_sources: sources } if goal[:verified] && status == :stale
          return { current_sources: sources } if status == :current

          {}
        end

        # The direct owner endpoint has no linked delivery. Confirm the
        # authorized batch still belongs to this goal at the point of use.
        def grade_sources_match?(goal_id:, current_sources: nil, **)
          return true unless @context[:pursuit]

          bound = initiative.source_receipts(goal_ids: [goal_id])[goal_id]
          !bound || (bound.any? && bound == current_sources)
        end

        private

        # The seal covers the original claim, work and review. The attempt
        # and exact cited spans distinguish a replacement from the old work.
        def pending_source_checks
          bindings = Array(@context[:goal_research]).to_h { |row| [row[:goal_id], row] }
          return {} if bindings.empty?

          Array(@context.dig(:pursuit, :goals)).each_with_object({}) do |goal, pending|
            row = bindings[goal[:id]]
            next unless row && row[:source_spans]&.any? && goal[:seal]
            next unless goal.values_at(:status, :stage) == %w[ready feedback] && !goal[:outcome]

            parts = [@scope, goal[:id], goal[:seal], row[:attempt_id], row[:primary_sources], row[:source_spans]]
            pending[goal[:id]] = { attempt_id: row[:attempt_id], digest: @store.digest(parts:) }
          end
        end

        # Keep the original audit intact. Only the evidence for selecting a
        # method omits the affected attempt and the check that credited it.
        def choose_supported_work(history:, **)
          blocked = @context[:excluded_source_checks]
          if blocked
            omitted = pending_source_checks.values.filter_map do |row|
              row[:attempt_id] if blocked.include?(row[:digest])
            end
            history = history.reject { |event| omitted.include?(event[:attempt_id] || event[:id]) }
          end
          goal_context.choose(history:, **)
        end

        def feedback_check?(goal:, checklist_only:, linked_rating:)
          return false unless goal && goal[:status] == 'ready' && goal[:requires_evidence]
          return false if checklist_only && goal[:deliverable] != 'checklist'

          if linked_rating
            details = Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::ChecklistEvidence
            return goal[:verified] && details.applies_to_goal?(goal:)
          end

          goal[:verified] || review_retry?(goal)
        end

        def review_retry?(row)
          row[:requires_review] && row[:reason].to_s == 'invalid_review' && row[:next_action].to_s == 'retry'
        end

        def source_bound?(row:)
          row[:requires_evidence] && (row[:verified] || row[:research] || row[:stage] == 'verify' || review_retry?(row))
        end

        # Executive owns the checked product and its exact citation spans.
        # The host reauthorizes one batch per selected goal. Only identifiers
        # and the verdict can leave this read except for the directly requested
        # answer, which can include verified passages for that request alone.
        def checked_sources(goal_ids:, delivery: nil, detail_checks_only: false)
          return {} if goal_ids.empty?

          checks = {}
          batches = initiative.source_receipts(goal_ids:) do |goal_id:, spans:, verify:, **|
            checks[goal_id] = { spans:, verify: }
          end
          batches = batches.slice(*checks.keys) if detail_checks_only
          batches.to_h do |id, sources|
            check = checks.fetch(id, {})
            display = nil
            if id == delivery && check[:verify]
              verifier = check.fetch(:verify)
              check = check.merge(verify: ->(texts:) { verifier.call(texts:) { |item| display = item } })
            end
            status = Legion::Gaia.citation_status(owner: @state[:owner], store: @store, sources:, **check)
            result = { status:, sources: }
            result[:artifact] = display if status == :current && display
            [id, result]
          end
        end

        def screen_sources(records:, requested: nil, delivery: nil)
          ids = records.filter_map do |row|
            next unless source_bound?(row:)

            row[:id] || row[:goal_id]
          end
          return records if ids.empty?

          visible = requested ? ids & requested : ids
          proofs = checked_sources(goal_ids: visible, delivery:)
          records.map do |row|
            id = row[:id] || row[:goal_id]
            next row unless ids.include?(id)

            status = proofs.dig(id, :status)
            if status == :current
              display = proofs.dig(id, :artifact)
              next row.merge(artifact: display) if id == delivery && display && row[:verified] && row[:artifact]

              next row
            end

            withheld_goal(row:, status:)
          end
        end

        def withheld_goal(row:, status:)
          hidden = row.except(:artifact, :research, :research_calls, :review_basis, :next_action).merge(verified: false)
          if status == :unsupported_details
            hidden.merge!(review_status: 'withheld', reason: 'unsupported_details')
            hidden[:next_action] = :retry if row[:stage] == 'feedback' && !row[:paused] && !row[:forget_pending]
          else
            hidden[:source_status] = 'withheld'
            hidden[:next_action] = :retry if status == :stale && row[:stage] == 'feedback' &&
                                             !row[:review_status] && !row[:paused] && !row[:forget_pending]
          end
          return hidden unless row.key?(:research_turns)

          hidden.merge(research_status: 'withheld', research_turns: [], research_withheld: true)
        end
      end
    end
  end
end
