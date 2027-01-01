# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    module CLI
      module ResearchPresentation
        include Legion::Logging::Helper

        private

        def blocked_work_message(item:, **)
          if blocked_evidence?(item: item) && Legion::CLI::Gaia::CITATION_REASONS.include?(item[:reason])
            return "Work blocked · #{item[:reason].tr('_', ' ')}"
          end
          return unless item.values_at(:status, :stage, :verified,
                                       :requires_review) == ['blocked', 'closed', false, true]
          return unless item[:outcome].nil? && [nil, 'current'].include?(item[:source_status])
          return unless [nil, 'standing', 'project'].include?(item[:scope])

          case item[:reason]
          when 'missing_review' then 'Work blocked · required review missing'
          when 'invalid_review' then 'Work blocked · required review could not be validated'
          end
        end

        # Completed work can explain why it is hidden. Only a current
        # owner response can offer another attempt, including in a project.
        def show_withheld_work(item:, **)
          return if paused?(item: item)

          message = blocked_work_message(item: item)
          return formatter.warn(message) if message
          return if item.key?(:deliverable) && !Legion::CLI::Gaia::REVIEW_APPROACHES.include?(item[:deliverable])
          return unless item[:verified] == false

          ready = item.values_at(:status, :stage) == %w[ready feedback]
          return unless ready || item.values_at(:status, :stage) == %w[completed closed]

          retryable = retryable_work?(item:, ready:)
          message = withheld_work_message(item:, retryable:)
          return unless message

          formatter.warn(message)
          return unless retryable

          project = item[:scope] == 'project' && options[:project] ? " --project #{options[:project]}" : ''
          formatter.info("To try again, run legion gaia feedback #{item[:id]} retry#{project}")
        end

        def retryable_work?(item:, ready:, **)
          valid_id = item[:id].is_a?(String) && Legion::CLI::Gaia::REFERENCE.match?(item[:id])
          ready && valid_id && item[:next_action] == 'retry'
        end

        def withheld_work_message(item:, retryable:, **)
          return 'Work withheld because its sources need to be checked again.' if retryable && source_recheck?(item:)
          return if item[:source_status] && item[:source_status] != 'current'
          return unless item[:reason] == 'unsupported_details' && item[:review_status] == 'withheld'

          if item[:deliverable] == 'checklist'
            'Checklist withheld because the cited sources do not support all its details.'
          else
            'Work withheld because GAIA could not verify a numeric limit.'
          end
        end

        def show_goal(item:, **)
          formatter.header('GAIA goal')
          fields = goal_fields(item:)
          formatter.detail(fields.reject { |_, value| value == '' })
          show_hold(item: item, kind: :goal) if paused?(item: item)
          show_withheld_work(item: item)
          show_goal_guidance(item:)
          if verified_work?(item: item) && item[:review_basis] == 'model_and_text_checks'
            formatter.info('Reviewed against the plan and quoted text. Check factual claims before relying on them.')
          end
          show_plan(label: 'Steps', rows: item[:steps])
          show_plan(label: 'Verification criteria', rows: item[:criteria])
          artifact = item[:artifact]
          return unless verified_work?(item: item)

          formatter.header(terminal_text(value: artifact[:title]))
          formatter.info(terminal_text(value: artifact[:body], multiline: true))
        end

        def show_goal_guidance(item:, **)
          return if paused?(item:) || item[:reason] == 'unsupported_details'

          project = item[:scope] == 'project' && options[:project] ? " --project #{options[:project]}" : ''
          if item[:stage]
            formatter.info('Inspect research turns with legion gaia review ' \
                           "#{terminal_text(value: item[:id])}#{project}")
          end
          return unless item[:status] == 'blocked' && item[:origin] == 'self' && item[:next_action] == 'retry'

          formatter.info('Work stopped before it passed review. To try again, use legion gaia ' \
                         'feedback GOAL_ID retry.')
        end

        def show_plan(label:, rows:, **)
          return unless rows.is_a?(Array) && !rows.empty?

          formatter.header(label)
          rows.each_with_index { |row, index| formatter.info("#{index + 1}. #{terminal_text(value: row)}") }
        end

        def show_review(goal:, data:, **)
          formatter.header('GAIA goal research')
          fields = review_fields(goal:)
          formatter.detail(fields.reject { |_, value| value.nil? || value == '' })
          show_withheld_work(item: goal)
          show_selection(goal: goal, data: data) if goal[:selection]
          case data[:research_status]
          when 'disabled' then return formatter.info('Research is disabled.')
          when 'withheld'
            data[:steps].each { |step| show_review_calls(step: step) }
            return formatter.info('Research details are unavailable in this context.')
          when 'legacy' then formatter.info('Only source references were retained for this earlier work.')
          end
          formatter.info('Some research is unavailable in this context.') if data[:research_withheld] == true
          return formatter.info('No research turns recorded for this goal.') if data[:steps].empty?

          show_review_steps(steps: data[:steps])
        end

        def show_review_steps(steps:, **)
          steps.each do |step|
            turns = step[:turns]
            references = step.fetch(:references, [])
            label = activity_text(item: step, fields: %i[status])
            formatter.spacer
            formatter.header("#{step[:stage].capitalize} · #{label} · #{turns.size} #{turns.one? ? 'turn' : 'turns'}")
            formatter.info('No research turns available for this stage.') if turns.empty? && references.empty?
            turns.each { |turn| show_research_turn(turn: turn) }
            references.each do |reference|
              formatter.info(terminal_text(value: "#{reference[:tool]} · #{reference[:id]}"))
              show_review_sources(sources: reference[:sources])
            end
          end
        end

        def show_review_calls(step:, **)
          step.fetch(:calls, []).each do |call|
            status = activity_text(item: call, fields: %i[status])
            formatter.info("#{step[:stage].capitalize} · Attempt #{call[:attempt]} · " \
                           "Round #{call[:round]} · #{call[:tool]} · #{status}")
            formatter.detail({ 'Stage outcome' => call[:outcome], 'Call ID' => call[:id] }, indent: 2)
          end
        end

        def show_selection(goal:, data:, **)
          return if options[:stage] || goal[:scope] != 'standing' || data[:research_withheld]
          return if data[:research_status] == 'withheld' || goal.values_at(:review_status,
                                                                           :source_status).include?('withheld')

          summary = goal[:selection]
          return unless summary.is_a?(Hash) && selection_ratings?(summary: summary)

          before = summary[:reviewed_approach]
          after = goal[:approach]
          return unless [before, after].all? { |name| Legion::CLI::Gaia::REVIEW_APPROACHES.include?(name) }

          message = selection_message(summary:, before:, after:)
          return unless message

          formatter.info(message)
          formatter.detail({
                             'Previous verified results' => summary[:verified_results],
                             'Your ratings' => "#{summary[:helpful]} helpful · #{summary[:unhelpful]} unhelpful",
                             'Last rating' => summary[:latest_outcome]
                           })
        end

        def selection_message(summary:, before:, after:, **)
          previous, current = [before, after].map { |name| name.tr('_', ' ') }
          if summary[:basis] == 'revised_after_feedback'
            return if before == after || summary[:helpful].positive?

            "After your feedback, GAIA switched from #{previous} to #{current}."
          elsif summary[:basis] == 'human_benefit'
            if before == after
              "GAIA kept the #{current} approach."
            else
              "Earlier work used #{previous}. This goal uses #{current}."
            end
          end
        end

        def selection_ratings?(summary:, **)
          count, helpful, unhelpful = summary.values_at(:verified_results, :helpful, :unhelpful)
          return false unless count.is_a?(Integer) && count.positive?
          return false unless [helpful, unhelpful].all? { |n| n.is_a?(Integer) && n.between?(0, count) }
          return false unless helpful + unhelpful == count

          (summary[:latest_outcome] == 'helpful' && helpful.positive?) ||
            (summary[:latest_outcome] == 'unhelpful' && unhelpful.positive?)
        end

        def show_research_turn(turn:, **)
          action = terminal_text(value: turn[:tool] || turn[:action])
          status = activity_text(item: turn, fields: %i[status])
          formatter.info(["Attempt #{turn[:attempt]}", "Turn #{turn[:round]}", action, status,
                          "#{turn[:duration_ms]} ms"].uniq.join(' · '))
          fields = {
            'Question' => terminal_text(value: turn[:question]),
            'Result' => terminal_text(value: turn[:summary]),
            'Assessment' => activity_text(item: turn, fields: %i[assessment]),
            'Provided to' => terminal_text(value: turn[:provided_to].join(', ')),
            'Turn ID' => terminal_text(value: turn[:id])
          }
          unless turn[:outcome] == turn[:status]
            fields['Stage outcome'] =
              activity_text(item: turn, fields: %i[outcome])
          end
          fields['Current plan'] = true if turn[:current_plan] == true
          fields['Current draft'] = true if turn[:current_draft] == true
          formatter.detail(fields.reject { |_, value| value == '' }, indent: 2)
          show_review_sources(sources: turn[:sources])
        end

        def show_review_sources(sources:, **)
          sources.each do |source|
            formatter.detail(
              { 'Source' => terminal_text(value: source[:id]),
                'Digest' => terminal_text(value: source[:digest]) }, indent: 4
            )
          end
        end

        # The report may contain arbitrary text in any language. Never send
        # agent-proposed ANSI control sequences or bidi overrides to the shell.
      end
    end
  end
end
