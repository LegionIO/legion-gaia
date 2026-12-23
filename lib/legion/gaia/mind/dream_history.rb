# frozen_string_literal: true

require 'time'
require 'legion/extensions/agentic/defense/epistemic_vigilance'
require 'legion/extensions/agentic/executive/goal_management/research'
require 'legion/extensions/agentic/language/settings'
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

        def append_review!(context:, entry:, narrative:, **)
          count = review_limit
          return [] if count.zero?

          history = review_history(context: context, scope: entry[:scope])
          texts = previous_narrations(context: context, history: history)
          entries = (history << entry).last(count)
          context[:dream_reviews] = entries
          if narrative
            texts = (texts << narrative).last(count)
            context[:dream_narrations] = { texts: texts, digest: @store.digest(parts: [entries, texts]) }
          else
            context.delete(:dream_narrations)
          end
          entries
        end
      end
    end
  end
end
