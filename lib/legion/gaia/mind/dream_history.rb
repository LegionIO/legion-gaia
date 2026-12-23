# frozen_string_literal: true

require 'time'
require 'legion/extensions/agentic/defense/epistemic_vigilance'
require 'legion/extensions/agentic/executive/goal_management/research'
require 'legion/extensions/agentic/language/helpers/dream'
require 'legion/extensions/agentic/language/settings'
require 'legion/gaia/mind/learning_goal'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Narrative is prior interpretation, separate from the recorded evidence.
      module DreamHistory
        include Legion::Logging::Helper

        # A read has no effect on Tick, a pending review or the scheduler.
        # Older snapshots have valid review receipts but no retained prose.
        def dream_history(identity:, project: nil, pursue: false, **)
          return { available: false, reason: :invalid_project } unless valid_project?(project)

          key = project ? @store.digest(parts: ['project', project]) : Legion::Gaia::Mind::Experience::GLOBAL
          state = @store.read(identity: identity)
          profile = dream_profile(state: state, context_key: key)
          return { available: true, reviews: 0, entries: [] } unless profile
          return { available: false, reason: :confirmation_required } if review_held?(context: profile.context)

          view = project_dream(identity: identity, state: state, profile: profile, context_key: key, pursue: pursue)
          history = view ? review_history(context: profile.context, scope: view[:scope]) : []
          texts = previous_narrations(context: profile.context, history: history)
          entries = history.last(texts.length).zip(texts).filter_map do |receipt, narrative|
            next unless eligible_narration?(text: narrative)

            { recorded_at: Time.at(0, receipt[:at], :microsecond).utc.iso8601(6),
              source: receipt[:source], disposition: receipt[:disposition],
              categories: receipt[:fingerprints].keys, narrative: narrative }
          end
          { available: true, reviews: history.length, entries: entries }
        end

        private

        # The worker and the preview read the same committed contact. A
        # suggestion to check a method is neither a new vote nor a new goal.
        def add_dream_feedback!(identity:, state:, profile:, evidence:, **)
          context = profile.context
          return unless context[:pursuit]
          return :withheld unless context[:attachment]

          subject = attachment_subject(identity: identity, state: state, context: context)
          return :withheld unless subject.restore(snapshot: context[:attachment])

          feedback = profile.partnership.approach_feedback
          return :withheld unless feedback
          return if feedback.empty?

          fit_feedback!(feedback: feedback, evidence: evidence)
        end

        # A supplemental check must fit alongside existing evidence.
        # An omitted item cannot leave the same review pending forever.
        def fit_feedback!(feedback:, evidence:, **)
          narrator = Legion::Extensions::Agentic::Language::Helpers::Dream
          baseline = narrator.project(tick_results: {}, evidence: evidence)
          additions = feedback.to_h { |row| feedback_item(row: row) }
          proposed = evidence.merge(outcomes: Array(evidence[:outcomes]) | additions.keys,
                                    next_checks: Array(evidence[:next_checks]) | additions.values.compact)
          packed = narrator.project(tick_results: {}, evidence: proposed)
          return unless baseline.all? { |key, items| (items - Array(packed[key])).empty? }

          summaries = additions.keys & Array(packed[:outcomes])
          return if summaries.empty?

          evidence[:outcomes] = Array(evidence[:outcomes]) | summaries
          checks = additions.values_at(*summaries).compact & Array(packed[:next_checks])
          evidence[:next_checks] = Array(evidence[:next_checks]) | checks if checks.any?
          :included
        end

        def feedback_item(row:, **)
          method = row[:approach].tr('_', ' ')
          latest = row[:latest_helpful] ? 'helpful' : 'unhelpful'
          summary = if row[:observations] == 1
                      "The person rated the #{method} approach #{latest}."
                    else
                      "Human ratings for #{method} include #{row[:helpful]} helpful " \
                        "and #{row[:unhelpful]} unhelpful. The latest was #{latest}."
                    end
          check = "Before reusing #{method}, check whether another approach fits the current need."
          [summary, row[:latest_helpful] ? nil : check]
        end

        def dream_preview(profile:, plan:, report:, prior:, preview:, generation:, **)
          target = preview[:inquiry]
          goal = target || profile.partnership.learning_goal(report: report)
          if settled_review?(profile: profile, plan: plan, report: report, inquiry: goal)
            packed = Legion::Extensions::Agentic::Language::Helpers::Dream.project(
              tick_results: {}, evidence: preview[:evidence]
            )
            fingerprints = packed.transform_values { |items| @store.digest(parts: items) }
            settled = review_signature(profile: profile, scope: preview[:scope], fingerprints: fingerprints)
            # Prior versions stored the full revision only for a complete projection.
            if !target && [settled, preview[:revision]].include?(prior&.dig(:settled))
              return preview.slice(:identity, :scope).merge(evidence: {}, unchanged: true)
            end

            preview[:settled] = settled
          end
          history = review_history(context: profile.context, scope: preview[:scope])
          preview[:prior_fingerprints] = history.last&.fetch(:fingerprints) || {}
          preview[:prior_narrations] = previous_narrations(context: profile.context, history: history)
          cue = source_cue(goal: plan[:selected], schedule: prior, generation: generation)
          preview[:memory_cue] = cue if cue
          preview
        end

        # A linked answer can change the next check without changing the
        # original hypothesis. The full revision still guards in-flight work.
        def review_signature(profile:, scope:, fingerprints:, **)
          @store.digest(parts: [scope, profile.context[:clarification_interest], fingerprints.sort_by(&:first)])
        end

        # Only direct agenda observations carry an input token and signal
        # index. A forecast, a technical result or a journal cannot supply one.
        def source_cue(goal:, schedule:, generation:, **)
          return unless goal && goal[:status] == 'active' && schedule&.dig(:conversation)

          ids = goal[:evidence_ids].filter_map { |id| id[/\A([a-f0-9]{64})\.\d+\z/, 1] }.uniq
          return if ids.empty?

          { conversation: schedule[:conversation], generation: generation, events: ids }
        end

        def review_held?(context:, **)
          context[:pending_removals]&.any? || context[:suspended_removals]&.any?
        end

        def settled_review?(profile:, plan:, report:, inquiry: nil, **)
          context = profile.context
          return false if context[:pending] || context[:pending_release_check] || context[:question]
          return false if review_held?(context: context) || (!inquiry && report[:hypotheses].any?)
          return false if plan[:goals].any? { |goal| Legion::Gaia::Mind::Agenda::OPEN.include?(goal[:status]) }

          report[:pursuits].none? { |goal| %w[active ready].include?(goal[:status]) }
        end

        def eligible_narration?(text:, **)
          return false unless text.is_a?(String) && text.valid_encoding? && text.match?(/\p{L}/)

          bound = Legion::Extensions::Agentic::Language.settings[:narrator][:dream_narrative_bytes]
          Legion::Extensions::Agentic::Defense::EpistemicVigilance.eligible_result?(
            text: text, **{ max_bytes: bound }.compact
          )
        end

        # Only completed research linked to this verified draft is eligible.
        # Retain the question for reflection without copying excerpts, source
        # IDs or tool arguments back into the model.
        def review_sources(pursuit:, **)
          return [] unless pursuit[:verified] && pursuit[:research]&.any?

          available = Legion::Extensions::Agentic::Executive::GoalManagement::Research.available_tools
          pursuit[:research].map { |call| call.fetch(:tool) }.uniq.filter_map do |tool|
            next unless available.include?(tool)

            case tool
            when Legion::Extensions::Agentic::Executive::KNOWLEDGE_RETRIEVE
              "Knowledge supplied passages for #{pursuit[:objective]}. Which revision supports the draft?"
            when Legion::Extensions::Agentic::Executive::APOLLO_QUERY
              "Apollo supplied prior observations for #{pursuit[:objective]}. What could contradict them?"
            when Legion::Extensions::Agentic::Executive::PLEXUS_REVIEW
              "Plexus reviewed #{pursuit[:objective]}. Which judgment still needs independent evidence?"
            when Legion::Extensions::Agentic::Executive::SYNAPSE_REFLECTION
              "Synapse found related outcomes for #{pursuit[:objective]}. Has the failing operation recovered?"
            end
          end
        end

        def review_limit
          limits = Legion::Extensions::Agentic::Language.settings[:narrator]
          [limits[:dream_history_limit], limits[:max_journal_size], Legion::Gaia::Settings::MIND_RECORD_LIMIT].min
        end

        def review_history(context:, scope:, **)
          count = review_limit
          return [] if count.zero?

          entries = context.fetch(:dream_reviews, []).last(count)
          entries.all? { |record| record[:scope] == scope } ? entries : []
        end

        # Keep the historical six-field receipts readable by earlier hosts.
        # A journal only belongs to the exact receipt window that committed it.
        def previous_narrations(context:, history:, **)
          journal = context[:dream_narrations]
          return [] if history.empty? || !journal.is_a?(Hash)

          texts = journal[:texts]
          receipts = context.fetch(:dream_reviews)
          return [] unless texts.is_a?(Array) && texts.size <= receipts.size && texts.all?(String)
          return [] unless journal[:digest] == @store.digest(parts: [receipts, texts])

          texts.last(history.length)
        end

        # Validate the original journal digest and current evidence before
        # rotating the review window. Only a delivered question can outlive it.
        def outstanding_inquiry(state:, context:, **)
          journal = context[:dream_narrations]
          return unless journal.is_a?(Hash) && journal[:inquiry].is_a?(Hash)
          return unless context[:question] || context.dig(:clarification_interest, :interested)

          partner = work_partnership(store: @store, state: state, context: context)
          case partner.learning_goal(report: partner.report)&.dig(:status)
          when :asked then Legion::Gaia::Mind::LearningGoal.pending_inquiry(context: context)
          when :awaiting_evidence then journal[:inquiry]
          end
        end

        def append_review!(state:, context:, entry:, narrative:, inquiry: nil, **)
          count = review_limit
          return [] if count.zero?

          history = review_history(context: context, scope: entry[:scope])
          texts = previous_narrations(context: context, history: history)
          pending = inquiry ? nil : outstanding_inquiry(state: state, context: context)
          entries = (history << entry).last(count)
          context[:dream_reviews] = entries
          if narrative || pending
            inquiry ||= context.dig(:dream_narrations, :inquiry) unless texts.empty?
            texts = narrative ? (texts << narrative).last(count) : []
            context[:dream_narrations] = { texts: texts, digest: @store.digest(parts: [entries, texts]) }
            if pending
              context[:dream_narrations][:inquiry] = pending
            elsif inquiry.is_a?(Hash) && entries.any? { |record| record[:revision] == inquiry[:review] }
              context[:dream_narrations][:inquiry] = inquiry
            end
          else
            context.delete(:dream_narrations)
          end
          entries
        end
      end
    end
  end
end
