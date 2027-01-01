# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    module CLI
      module Response
        include Legion::Logging::Helper

        private

        def validate_review!(data:, stage:, **)
          goal = data[:goal]
          valid_goal = [true, false].include?(goal[:verified]) && goal.values_at(:status, :stage).all?(String)
          raise Legion::CLI::Error, 'Invalid GAIA review goal' unless valid_goal

          steps = data[:steps]
          valid = data[:research_status].is_a?(String) && steps.is_a?(Array) &&
                  steps.all? { |step| review_step?(step:, data:) }
          raise Legion::CLI::Error, 'Invalid GAIA goal review' unless valid
          return unless stage && (!steps.one? || steps.first[:stage] != stage)

          raise Legion::CLI::Error,
                'GAIA returned a different research stage'
        end

        def review_step?(step:, data:, **)
          step.is_a?(Hash) && Legion::CLI::Gaia::REVIEW_STAGES.include?(step[:stage]) &&
            step[:status].is_a?(String) && step[:turns].is_a?(Array) &&
            review_references?(references: step.fetch(:references, [])) && review_calls?(step:, data:) &&
            step[:turns].all? { |turn| review_turn?(turn:, stage: step[:stage]) }
        end

        # The owner response can retain call receipts after the underlying findings are retired.
        def review_calls?(step:, data:, **)
          return true unless step.key?(:calls)

          goal = data[:goal]
          return false unless blocked_evidence?(item: goal) && %w[standing project].include?(goal[:scope])
          return false unless data[:research_status] == 'withheld' && data[:research_withheld] == true
          return false unless step[:turns].empty? && step.fetch(:references, []).empty? && step[:calls].is_a?(Array)

          require 'legion/extensions/agentic/executive/settings'
          step[:calls].all? { |call| review_call?(call: call, stage: step[:stage]) }
        end

        def review_call?(call:, stage:, **)
          unless call.is_a?(Hash) && call.size == 6 && call[:id].is_a?(String) && call[:id].match?(/\A[0-9a-f]{64}\z/)
            return false
          end
          return false unless call.values_at(:attempt, :round).all? do |number|
            number.is_a?(Integer) && number.positive?
          end
          return false unless Legion::Extensions::Agentic::Executive::RESEARCH_OPERATIONS.value?(call[:tool])
          return false unless %w[observed no_evidence unavailable rejected].include?(call[:status])

          %w[blocked deferred retry].include?(call[:outcome]) ||
            { 'plan' => %w[planned], 'work' => %w[drafted],
              'verify' => %w[ready replan] }.fetch(stage).include?(call[:outcome])
        end

        def review_turn?(turn:, stage:, **)
          return false unless turn.is_a?(Hash) && turn[:stage] == stage
          return false unless turn.values_at(:id, :action, :status, :summary, :outcome).all?(String)
          return false unless turn.values_at(:question, :tool, :assessment).compact.all?(String)
          return false unless turn.values_at(:round, :attempt).all? do |number|
            number.is_a?(Integer) && number.positive?
          end
          return false unless turn[:duration_ms].is_a?(Integer) && !turn[:duration_ms].negative?
          return false unless turn[:provided_to].is_a?(Array) && turn[:provided_to].all?(String)

          review_sources?(sources: turn[:sources])
        end

        def review_references?(references:, **)
          references.is_a?(Array) && references.all? do |reference|
            reference.is_a?(Hash) && reference.values_at(:id, :tool).all?(String) &&
              review_sources?(sources: reference[:sources])
          end
        end

        def review_sources?(sources:, **)
          sources.is_a?(Array) && sources.all? do |source|
            next false unless source.is_a?(Hash)

            id = source[:id]
            (id.is_a?(String) || id.is_a?(Integer)) && source[:digest].is_a?(String)
          end
        end

        def forget_pending?(item:, **)
          item[:forget_pending] == true
        end

        def paused?(item:, **)
          forget_pending?(item: item) || item[:paused] == true
        end

        def show_hold(item:, kind:, **)
          if kind == :goal && !forget_pending?(item: item)
            return formatter.warn("Goal #{terminal_text(value: item[:id])} is paused. Review the concept on hold.")
          end

          choices = if kind == :concept
                      'keep ID or forget ID --confirm'
                    else
                      'feedback ID kept or feedback ID forgotten --confirm'
                    end
          formatter.warn("#{kind.capitalize} #{terminal_text(value: item[:id])} is on hold. " \
                         "In legion gaia, choose #{choices}.")
        end

        def evidence_count(item:, **)
          item.key?(:evidence_count) ? item[:evidence_count].to_i : Array(item[:evidence_ids]).length
        end

        def verified_work?(item:, **)
          !paused?(item: item) && item[:verified] == true && %w[ready completed].include?(item[:status]) &&
            %w[feedback closed].include?(item[:stage]) && item[:artifact].is_a?(Hash)
        end

        def blocked_evidence?(item:, **)
          item[:requires_evidence] == true && item[:verified] == false && item.values_at(:status,
                                                                                         :stage) == %w[blocked
                                                                                                       closed] &&
            !paused?(item: item) && item[:review_status] != 'withheld' && [nil,
                                                                           'current'].include?(item[:source_status])
        end

        # A source refresh is distinct from a withheld review or a completed judgment.
        def source_recheck?(item:, **)
          item[:source_status] == 'withheld' && item[:requires_evidence] == true &&
            !item.key?(:review_status) && !item.key?(:reason) && !item.key?(:outcome)
        end

        def goal_fields(item:, **)
          {
            'ID' => terminal_text(value: item[:id]),
            'Status' => terminal_text(value: goal_status_label(item: item)),
            'Stage' => terminal_text(value: item[:stage]),
            'Outcome' => recorded_outcome(item: item),
            'Objective' => terminal_text(value: item[:objective] || item[:content]),
            'Why' => terminal_text(value: item[:why]),
            'Benefit' => terminal_text(value: item[:benefit]),
            'Approach' => terminal_text(value: item[:approach]),
            'Evidence' => evidence_count(item: item),
            'Constraints' => terminal_text(value: item[:constraint_count]),
            'Replans' => terminal_text(value: item[:replans])
          }
        end

        def review_fields(goal:, **)
          {
            'Goal' => terminal_text(value: goal[:id]),
            'Objective' => terminal_text(value: goal[:objective]),
            'Scope' => activity_text(item: goal, fields: %i[scope]),
            'Progress' => activity_text(item: goal.merge(status: goal_status_label(item: goal)),
                                        fields: %i[status stage]),
            'Approach' => activity_text(item: goal, fields: %i[approach]),
            'Attempts' => terminal_text(value: goal[:attempts]),
            'Replans' => terminal_text(value: goal[:replans]),
            'Verified' => goal[:verified],
            'Outcome' => activity_text(item: goal, fields: %i[outcome])
          }
        end
      end
    end
  end
end
