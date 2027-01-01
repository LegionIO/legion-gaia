# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    module CLI
      module Presentation
        include Legion::Logging::Helper

        private

        def show_mind(data:, **)
          candidates = [data[:selected_pursuit], data[:selected_goal]].compact
          goals = Array(data[:goals]) + Array(data[:pursuits])
          held_ids = (goals + candidates).filter_map { |item| item[:id] if paused?(item: item) }
          selected = candidates.find { |item| !held_ids.include?(item[:id]) }
          scopes = data[:scopes].is_a?(Hash) ? data[:scopes] : {}
          heading = if scopes[:goals] == 'standing'
                      'GAIA partner report · standing goals and decisions'
                    else
                      'GAIA partner report'
                    end
          formatter.header(heading)
          formatter.detail(mind_fields(data:, selected:))
          show_understanding(summary: data[:understanding])
          show_explanations(data: data)
          show_agenda(data: data, held_ids: held_ids)
          show_activity(activity: data[:activity], scopes: scopes)
        end

        def mind_fields(data:, selected:, **)
          preferences = data.fetch(:preferences, {}).map { |key, value| "#{key}=#{value}" }
          {
            'Observed turns' => data[:observations],
            'Current goal' => terminal_text(value: selected&.dig(:content) ||
                                                                   selected&.dig(:objective) || 'No active goal'),
            'Evidence' => selected ? evidence_count(item: selected) : 0,
            'Preferences' => if preferences.empty?
                               'None yet'
                             else
                               terminal_text(value: preferences.join(', '))
                             end,
            'Concepts' => Array(data[:concepts]).length,
            'Hypotheses' => Array(data[:hypotheses]).length
          }
        end

        def show_activity(activity:, scopes:, **)
          return unless activity.is_a?(Hash)

          dream, work = activity.values_at(:dream, :work)
          rows = {}
          if dream.is_a?(Hash) && !dream.empty?
            last = activity_text(item: dream, fields: %i[last_outcome last_attempt_at])
            rows['Last dream review'] = last.empty? ? 'None yet' : last
            rows['Next review'] = activity_text(item: dream, fields: %i[status reason next_due_at])
          end
          if work.is_a?(Hash) && !work.empty?
            rows['Work'] = activity_text(item: work, fields: %i[status reason next_due_at])
            rows['Active goals'] = work[:active_goals] if work[:active_goals].is_a?(Integer)
            rows['Pending measurements'] = work[:pending_measurements] if work[:pending_measurements].is_a?(Integer)
            rows['Selected check'] = activity_text(item: work, fields: %i[focus method]) if work[:focus]
          end
          rows.merge!(learning_goal_rows(goal: activity[:learning_goal]))
          rows.delete_if { |_key, value| value == '' }
          return if rows.empty?

          formatter.header(scopes[:activity] == 'current_project' ? 'Current project activity' : 'Activity')
          formatter.detail(rows)
        end

        def learning_goal_rows(goal:, **)
          return {} unless goal.is_a?(Hash) && goal[:method] == 'clarification'
          return {} unless goal.values_at(:objective, :question, :countercheck).all?(String)

          rows = {
            'Learning goal' => terminal_text(value: goal[:objective]),
            'Question' => terminal_text(value: goal[:question]),
            'Countercheck' => terminal_text(value: goal[:countercheck]),
            'Next action' => activity_text(item: goal, fields: %i[status next_action])
          }
          rows['Observations supporting this question'] = goal[:evidence_count] if goal[:evidence_count].is_a?(Integer)
          rows
        end

        def activity_text(item:, fields:, **)
          fields.filter_map do |key|
            value = item[key]
            next unless value.is_a?(String) && !value.strip.empty?

            terminal_text(value: value.tr('_', ' '))
          end.join(' · ')
        end

        def show_explanations(data:, **)
          Array(data.dig(:decision, :reasons)).each { |reason| formatter.info("Why · #{terminal_text(value: reason)}") }
          Array(data[:anticipations]).each do |prediction|
            subject = prediction[:task].to_s.tr('_', ' ')
            signal = prediction[:focus] || 'uncertain'
            history = "#{prediction[:support]} of #{prediction[:opportunities]} conversations"
            formatter.info(terminal_text(value: "Expected follow-up for #{subject} · #{signal} (#{history})"))
          end
        end

        def show_agenda(data:, held_ids:, **)
          (Array(data[:concepts]) + Array(data[:hypotheses])).each do |item|
            show_hold(item: item, kind: :concept) if forget_pending?(item: item)
          end
          Array(data[:goals]).each do |goal|
            next show_hold(item: goal, kind: :goal) if held_ids.include?(goal[:id])

            text = "#{goal[:id]} [#{goal_status_label(item: goal)}] " \
                   "#{goal[:content]}#{agenda_note(item: goal)}"
            formatter.info(terminal_text(value: text))
          end
          Array(data[:preparations]).each do |item|
            next if held_ids.include?(item[:goal_id])

            formatter.info(terminal_text(value: "Prepared for #{item[:goal_id]} — #{item[:first_check]}"))
          end
          show_pursuits(items: Array(data[:pursuits]), held_ids:)
        end

        def show_pursuits(items:, held_ids:, **)
          items.each do |item|
            next show_hold(item: item, kind: :goal) if held_ids.include?(item[:id])

            label = item[:objective] || item[:topic]
            text = "#{item[:id]} [#{goal_status_label(item: item)} · #{item[:stage]}] " \
                   "#{label}#{agenda_note(item: item)}"
            formatter.info(terminal_text(value: text))
            show_withheld_work(item: item)
          end
        end

        # A stored ready state can outlive its evidence. Keep the original status in JSON.
        def goal_status_label(item:, **)
          return 'on hold' if paused?(item: item)
          return 'work withheld' if item[:status] == 'ready' && item[:verified] == false

          item[:status]
        end

        def agenda_note(item:, **)
          outcome = recorded_outcome(item: item)
          return " · outcome #{outcome}" unless outcome.empty?
          return '' unless item.values_at(:status, :stage) == %w[ready feedback] && verified_work?(item: item)

          ' · work ready for review'
        end

        def recorded_outcome(item:, **)
          return '' if paused?(item: item)

          activity_text(item: item, fields: %i[outcome])
        end

        def show_understanding(summary:, **)
          return unless summary.is_a?(Hash) && summary[:status].is_a?(String)

          status = terminal_text(value: summary[:status])
          reason = terminal_text(value: summary[:reason])
          status = 'partial review' if status == 'partial'
          status = "#{status} (#{reason})" unless reason.empty?
          formatter.info("Understanding · #{status} · #{summary[:interpreted].to_i} interpreted · " \
                         "#{summary[:fallback].to_i} fallback")
        end

        def show_concepts(data:, **)
          items = data[:concepts]
          formatter.header("GAIA concepts (#{items.size} of #{data[:total].to_i})")
          formatter.info('No concepts yet.') if items.empty?
          items.each do |item|
            label = item[:tentative] ? 'hypothesis' : item[:kind]
            label = "#{label} · on hold pending a forget decision" if forget_pending?(item: item)
            formatter.info(terminal_text(value: "#{item[:id]} [#{label}] #{item[:topic]} · #{item[:value]}"))
          end
        end

        def show_concept(item:, **)
          formatter.header(item[:tentative] ? 'GAIA hypothesis' : 'GAIA concept')
          formatter.detail({
                             'ID' => terminal_text(value: item[:id]),
                             'Topic' => terminal_text(value: item[:topic]),
                             'Value' => terminal_text(value: item[:value]),
                             'Kind' => terminal_text(value: item[:kind]),
                             'Scope' => terminal_text(value: item[:scope]),
                             'Source' => terminal_text(value: item[:source]),
                             'Confidence' => terminal_text(value: item[:confidence]),
                             'Evidence' => evidence_count(item: item)
                           })
          show_hold(item: item, kind: :concept) if forget_pending?(item: item)
        end
      end
    end
  end
end
