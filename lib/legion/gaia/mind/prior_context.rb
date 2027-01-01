# frozen_string_literal: true

require 'legion/extensions/agentic/attention/helpers/references'
require 'legion/extensions/agentic/attention/settings'
require 'legion/extensions/agentic/language/partner_insights'
require 'legion/gaia/mind/retained_question'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # An interpretation may nominate only a prior from this owner and
      # project. The model sees a temporary alias, never a durable identifier.
      module PriorContext
        include Legion::Logging::Helper

        def prior(conversation:, content:, **)
          return [] unless @context[:knowledge]

          language = Legion::Settings[:extensions][:agentic][:language][:partner]
          attention = Legion::Settings[:extensions][:agentic][:attention][:references]
          Legion::Extensions::Agentic::Language.validate_partner!(partner: language)
          Legion::Extensions::Agentic::Attention::Helpers::References.validate!(references: attention)
          limit = [language[:max_prior], attention[:max_references]].min
          return [] if limit.zero?

          data = knowledge
          goals = nil
          if prepared_request?(content:, limit:)
            return [] if content.bytesize > attention[:max_bytes]

            goals = initiative.goals
            named = requested_draft(content:, goals:, facts: data[:facts], max_bytes: language[:max_value_bytes])
            return named if named
          end

          recent_limit = [language[:max_continuation_references], attention[:max_recent]].min
          recent = antecedents(data, conversation).uniq
          recent = [] if recent.size > recent_limit
          nearby = ranked_references(data: data, content: content, recent: recent, limit: limit)
          return [] if nearby.empty?

          prior_rows(nearby:, recent:, limit:, max_bytes: language[:max_value_bytes], goals: goals || initiative.goals)
        end

        # This transient candidate carries no question text. It cannot
        # select a fact until an independent signed occurrence matches.
        def question_need(frame:, prior:, anchor:, **)
          params = frame.metadata
          return if anchor || params[:in_reply_to] || !params[:cold_human] || !params[:event_key]
          return unless frame.channel_id.to_s == 'api' && frame.content_type.to_s == 'text'

          questions = Legion::Extensions::Agentic::Language::PartnerInsights::Grounding::QUESTIONS
          return unless frame.content.match?(questions)

          claims = prior.reject { |row| row[:kind] == 'goal' }
          return unless claims.one? && claims.first.values_at(:kind, :source) == %w[need explicit]

          { id: claims.first[:id], bytes: frame.content.bytesize }
        end

        # The original Learning job still decides new evidence. A projection
        # may recall a prior need without changing the recorded turn.
        def queued_question(turn:, **, &)
          candidate = turn[:question_need]
          return turn unless candidate && eligible_question?(turn: turn)

          limits = Legion::Settings[:extensions][:agentic][:language][:partner]
          count = limits[:max_recent_messages]
          return turn unless count.positive? && candidate[:bytes] <= limits[:max_recent_bytes]

          previous = matching_question(turn: turn, count: count, &)
          return turn unless previous && earlier_need(input: previous, id: candidate[:id])

          turn.merge(relevant_ids: [candidate[:id]], reused_need_id: candidate[:id])
        end

        private

        def eligible_question?(turn:)
          return false unless Legion::Settings[:gaia][:learning][:understand_conversations]
          return false unless turn[:dialogue_scope] == (@state[:history_epoch] || @state[:generation])
          return false if turn.values_at(:routing_only, :reaction, :withdrawal, :clarification).any?
          return false if %i[signals preferences relevant_ids].any? { |key| Array(turn[key]).any? }

          latest = @context.fetch(:last_inputs).last
          latest && latest[:id] == turn[:input_id] && latest[:human_proof] && turn[:input_digest]
        end

        def matching_question(turn:, count:)
          rows = @context.fetch(:last_inputs).last(count + 1)
          rows.pop
          rows.reverse_each.find do |row|
            thread = row[:conversation]
            next if thread == turn[:conversation] || !row[:human_proof]

            anchor = dialogue_anchor(conversation: thread)
            next unless anchor && anchor[:input_id] == row[:id]

            row[:human_proof] == yield(state: @state, thread:, anchor:, digest: turn[:input_digest])
          end
        end

        def earlier_need(input:, id:, **)
          return if held?(id)

          data = knowledge
          fact = data[:facts].find { |row| row[:id] == id }
          return unless fact && fact.values_at(:kind, :source) == %w[need explicit]
          return if fact[:evidence_ids].include?(input[:id])
          return if %i[evidence_requirement review_requirement deliverable_requirement].any? { |key| fact[key] }

          link = data[:episodes].find { |row| row[:id] == input[:id] && row[:conversation] == input[:conversation] }
          id if link && link[:fact_ids] == [id]
        end

        def prepared_request?(content:, limit:)
          return false unless @context[:pursuit] && content.is_a?(String) && content.valid_encoding?
          return false if limit < 2 || Legion::Settings[:gaia][:learning][:context][:max_prior_goals].zero?

          Legion::Extensions::Agentic::Language::PartnerInsights::ReferenceLinks.prepared_request?(text: content.strip)
        end

        # Resolve titles before ranking or trimming. Two drafts with the
        # same name cannot become one because only one fits in the prompt.
        def requested_draft(content:, goals:, facts:, max_bytes:)
          links = Legion::Extensions::Agentic::Language::PartnerInsights::ReferenceLinks
          matches = goals.select do |goal|
            next unless goal[:status] == 'ready' && goal[:verified]

            links.requested_title?(content:, title: goal.dig(:artifact, :title))
          end
          return if matches.empty?
          return [] unless matches.one?

          requested_rows(goal: matches.first, facts:, max_bytes:)
        end

        # Do not bring the title or body into generic topic ranking. Only
        # check documentary access for a single, directly requested draft.
        def requested_rows(goal:, facts:, max_bytes:)
          return [] if initiative.paused?(goal:)

          source = facts.find { |fact| fact[:id] == goal[:need_id] }
          return [] unless source && !held?(source[:id]) && !source[:reason]
          return [] unless screen_sources(records: [goal]).first[:verified]

          need = prior_fact(source, false)
          draft = prior_goal(need:, goal:, max_bytes:)
          [need, draft.merge(verified_title: goal.dig(:artifact, :title), work_revision: work_revision(goal:))]
        end

        # A replan can keep the same goal ID. Only the selected revision may
        # supply this person's requested answer, even after a delayed model call.
        def work_revision(goal:)
          @store.digest(parts: [@scope, *goal.values_at(:id, :need_id, :revision, :artifact, :research)])
        end

        def replaced_draft?(turn:, goal:)
          turn[:work_revision] && turn[:requested_goal_id] == goal[:id] && turn[:work_revision] != work_revision(goal:)
        end

        def prior_fact(row, same_thread)
          row.slice(:id, :kind, :scope, :topic, :value, :source, :cues).merge(same_thread:)
        end

        def prior_goal(need:, goal:, max_bytes:)
          objective = goal[:objective]
          label = objective.bytesize <= max_bytes ? objective : need[:value]
          need.merge(id: goal[:id], kind: 'goal', value: label)
        end

        def ranked_references(data:, content:, recent:, limit:)
          rows = (data[:facts] + data[:hypotheses]).reject { |row| held?(row[:id]) }.to_h { |row| [row[:id], row] }
          references = Legion::Extensions::Agentic::Attention::Helpers::References
          cues = references.reference_cues(content: content)
          cues = (cues + prior_question_cues(references: references)).uniq.first(
            Legion::Settings[:extensions][:agentic][:attention][:references][:max_cues]
          )
          ids = Legion::Extensions::Agentic::Attention::Helpers::References.rank_references(
            candidates: rows.values, cues: cues, recent_ids: recent, limit: limit
          )
          ids.filter_map do |id|
            prior_fact(rows[id], recent.include?(id)) if rows.key?(id)
          end
        end

        def prior_question_cues(references:)
          Legion::Gaia::Mind::RetainedQuestion.rows(context: @context).each do |row|
            current = current_question(source: row[:source])
            next unless current[:status] == :current

            cues = references.reference_cues(content: current[:question])
            return cues unless cues.empty?
          end
          []
        end

        # A goal counts against the same disclosure budget as its source.
        # Truncation must not make an ambiguous "that one" unambiguous.
        def prior_rows(nearby:, recent:, limit:, max_bytes:, goals:)
          goal_limit = Legion::Settings[:gaia][:learning][:context][:max_prior_goals]
          related = related_goals(nearby:, max_bytes:, goals:)
          count = [limit - goal_limit, 1].max
          rows = (nearby.first(count) + related.first(goal_limit) + nearby.drop(count)).first(limit)
          ids = related.filter_map { |goal| goal[:id] if goal[:same_thread] }
          rows.each { |row| row[:same_thread] = false } unless ((recent + ids) - rows.map { |row| row[:id] }).empty?
          rows
        end

        def related_goals(nearby:, max_bytes:, goals:)
          goals.reverse.filter_map do |goal|
            next unless %w[active ready].include?(goal[:status]) && !initiative.paused?(goal:)

            need = nearby.find { |row| row[:id] == goal[:need_id] }
            prior_goal(need:, goal:, max_bytes:) if need
          end
        end
      end
    end
  end
end
