# frozen_string_literal: true

require 'legion/gaia/mind/retained_question'
require 'legion/gaia/mind/dream_retained_question'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Build inspectable dream inputs from the current owner projection.
      module DreamEvidence
        include Legion::Logging::Helper

        private

        def dream_evidence(identity:, state:, profile:, report:, agenda:, **)
          evidence = agenda.transform_values(&:dup)
          source_occurrences = []
          facts = report[:concepts].reject { |row| row[:forget_pending] || row[:paused] }
          pursuit = add_dream_observations!(facts: facts, report: report, evidence: evidence,
                                            source_occurrences: source_occurrences)
          hypotheses = report[:hypotheses].filter_map do |row|
            text = profile.partnership.dream_hypothesis(row: row)
            if text
              append_dream_source!(source_occurrences: source_occurrences, field: :hypotheses,
                                   text: text, row: row)
            end
            text
          end
          evidence[:hypotheses] = hypotheses unless hypotheses.empty?
          preferences = profile.preferences.map { |domain, row| "#{domain} preference is #{row[:value]}" }
          evidence[:preferences] = preferences unless preferences.empty?
          feedback = add_dream_feedback!(identity: identity, state: state, profile: profile, evidence: evidence)
          access = dream_research_access(profile:, report:, pursuit:, evidence:, feedback:)
          [evidence, feedback, access, source_occurrences]
        end

        def add_dream_observations!(facts:, report:, evidence:, source_occurrences:, **)
          return if facts.empty?

          # Memory returns newest first. Keep the source of the live goal in
          # view even if there is only space for one observation.
          pursuit = report[:selected_pursuit] || report[:pursuits].reverse.find do |goal|
            goal[:status] == 'ready' && goal[:verified] && !goal[:paused] && !goal[:forget_pending]
          end
          need = facts.find { |row| row[:id] == pursuit[:need_id] } if pursuit
          ordered = need ? [need] | facts : facts
          evidence[:observations] = ordered.map do |row|
            text = "#{row[:topic]} (#{row[:source]} #{row[:kind]}) #{row[:value]}"
            append_dream_source!(source_occurrences: source_occurrences, field: :observations, text: text, row: row)
            text
          end
          return unless need

          add_dream_progress!(pursuit: pursuit, evidence: evidence)
          pursuit
        end

        def append_dream_source!(source_occurrences:, field:, text:, row:, **)
          evidence = Array(row[:evidence]).filter_map do |item|
            item.slice(:id, :basis) if item.is_a?(Hash) && Array(row[:evidence_ids]).include?(item[:id])
          end
          origin = row.slice(:id, :kind, :source, :evidence_ids)
          origin[:evidence] = evidence unless evidence.empty?
          source_occurrences << { field: field, text: text, origins: [origin] }
        end

        def add_dream_progress!(pursuit:, evidence:, **)
          if pursuit[:status] == 'ready'
            evidence[:outcomes] ||= []
            evidence[:outcomes] << "Reviewed and awaiting feedback on #{pursuit[:objective]}"
          else
            evidence[:open_goals] ||= []
            evidence[:open_goals].unshift("#{pursuit[:objective]} (#{pursuit[:stage]})")
            checks = Array(pursuit[:criteria]) + Array(pursuit[:steps])
            evidence[:next_checks] = checks | Array(evidence[:next_checks]) if checks.any?
          end
        end

        def elect_dream_inquiry(partner:, report:, plan:, context:, evidence:, source_occurrences:, **)
          return if plan[:selected]

          inquiry, current_wonder = dream_inquiry_with_current_wonder(partner: partner, report: report,
                                                                      context: context)
          candidate = dream_evidence_candidate(inquiry: inquiry, current_wonder: current_wonder)
          if candidate
            append_dream_evidence!(evidence: evidence, source_occurrences: source_occurrences, candidate: candidate)
            return inquiry
          end

          evidence[:hypotheses] = [inquiry[:cue]] if inquiry && evidence.key?(:hypotheses)
          inquiry
        end

        def dream_inquiry_with_current_wonder(partner:, report:, context:, **)
          inquiry = partner.dream_inquiry(report: report)
          return [inquiry, nil] if inquiry

          current_wonder = current_dream_wonder(partner: partner, context: context)
          if current_wonder && Legion::Settings[:gaia][:learning][:conversation].is_a?(Hash)
            inquiry = partner.dream_inquiry(report: report, wonder: current_wonder)
          end
          [inquiry, current_wonder]
        end

        def dream_evidence_candidate(inquiry:, current_wonder:, **)
          source = inquiry&.dig(:source) || current_wonder&.dig(:source)
          question = inquiry&.dig(:cue) || current_wonder&.dig(:question)
          return unless source && question

          revision = inquiry&.dig(:revision) || current_wonder&.dig(:revision)
          return unless revision

          { source: source, question: question, revision: revision,
            trace_ids: Array(current_wonder&.dig(:trace_ids)) }
        end

        def append_dream_evidence!(evidence:, source_occurrences:, candidate:, **)
          evidence[:questions] = [candidate[:question]]
          source_occurrences << { field: :questions, text: candidate[:question], origins: [
            { kind: 'wonder', source: candidate[:source], revision: candidate[:revision],
              trace_ids: candidate[:trace_ids] }
          ] }
        end

        def current_dream_wonder(partner:, context:, **)
          Legion::Gaia::Mind::RetainedQuestion.rows(context: context).each do |row|
            current = partner.current_question(source: row[:source])
            next unless current[:status] == :current && current[:support] == :known && current[:trace_ids].any?

            packed = Legion::Extensions::Agentic::Language::Helpers::Dream.project(
              tick_results: {}, evidence: { questions: [current[:question]] }
            )
            return current if packed[:questions] == [current[:question]]
          end
          nil
        end

        def dream_preview_input(identity:, state:, profile:, plan:, review:, constraints:, evidence:,
                                source_occurrences:, inquiry:, **)
          partner = profile.partnership
          parts = [partner.scope, state[:history_epoch], plan[:vetoes], evidence.fetch(:preferences, []), review]
          parts << :withheld if constraints[:feedback] == :withheld || review_held?(context: profile.context)
          parts << constraints[:access] if constraints[:access]
          scope = @store.digest(parts: parts)
          revision = review_input(profile: profile, scope: scope, goal: plan[:selected], evidence: evidence,
                                  source_occurrences: source_occurrences)
          prior = scheduled_projects(state: state).find { |row| row[:context_key] == profile.context[:key] }
          packed = Legion::Extensions::Agentic::Language::Helpers::Dream.project(
            tick_results: {}, evidence: evidence, source_occurrences: source_occurrences, include_sources: true
          )
          retained_question = Legion::Gaia::Mind::DreamRetainedQuestion.binding(source_occurrences: source_occurrences)
          preview = { identity: identity, scope: scope, evidence: evidence, review: review, revision: revision,
                      inquiry: inquiry&.dig(:target), source_occurrences: source_occurrences,
                      packed_source_occurrences: packed[:source_occurrences],
                      conversation: inquiry&.dig(:conversation), retained_question: retained_question }.compact
          [preview, prior]
        end

        def review_input(profile:, scope:, goal:, evidence:, source_occurrences: [], **)
          context = profile.context
          pending = context.slice(:pending_release_check, :pending_removals, :suspended_removals, :question, :work_due)
          cutoff = goal&.slice(:id, :revision, :evidence_ids, :deadline)
          @store.digest(parts: [scope, profile.partnership.revision, cutoff, evidence, source_occurrences, pending])
        end
      end
    end
  end
end
