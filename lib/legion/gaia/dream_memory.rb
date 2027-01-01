# frozen_string_literal: true

require 'digest/sha2'
require 'legion/gaia/settings'
require 'legion/json'
require 'legion/gaia/key_encoding'
require 'legion/gaia/mind/retained_question'
require 'legion/logging/helper'

module Legion
  module Gaia
    # Resolve only the human events behind the active goal. Ranking reads
    # local records without reinforcing them. Nothing from a trace is copied
    # into the journal, prompt or the next phase.
    module DreamMemory
      class << self
        include Legion::Logging::Helper

        def audit(runner:, identity:, context_key:, cue:, limit: nil, query_terms: [], **, &consumed)
          return { status: :skipped, reason: :no_relevant_query } unless cue

          scope = Legion::Gaia::PhaseWiring.private_runner_scope(identity: identity)
          methods = %i[retrieve_by_domain retrieve_ranked]
          unless scope && Legion::Gaia::PhaseWiring.scoped_runner_api?(runner: runner, methods: methods)
            return { status: :unavailable, reason: :identity_scope_unsupported }
          end
          return { status: :unavailable, reason: :contained } unless Legion::Gaia.private_capability?(capability: :read)

          maximum = Legion::Settings[:gaia][:knowledge][:memory_audit_limit].clamp(1, 100)
          limit = limit.nil? ? maximum : limit.clamp(0, maximum)
          return { status: :skipped, reason: :tick_budget_exhausted } if limit.zero?
          if cue.dig(:source, :kind) == 'wonder'
            return audit_question(runner: runner, scope: scope, key: context_key, cue: cue, limit: limit,
                                  query_terms: query_terms, &consumed)
          end

          contact = cue.slice(:generation, :events).merge(context_key: context_key)
          matches = runner.retrieve_by_domain(domain_tag: "partner:#{identity}", limit: limit, contact: contact,
                                              **scope)
          failure = Legion::Gaia::PhaseWiring.memory_failure(result: matches)
          return failure if failure

          candidates = Legion::Gaia::PhaseWiring.memory_traces(result: matches).first(limit)
          sources = supporting_traces(traces: candidates, scope: scope, key: context_key, cue: cue)
          return { status: :skipped, reason: :no_candidates } if sources.empty?

          ids = sources.map { |trace| trace.fetch(:trace_id) }
          result = runner.retrieve_ranked(trace_ids: ids, **scope)
          failure = Legion::Gaia::PhaseWiring.memory_failure(result: result)
          return failure if failure

          ranked = Legion::Gaia::PhaseWiring.memory_traces(result: result).first(limit)
          verified = supporting_traces(traces: ranked, scope: scope, key: context_key, cue: cue)
          summarize(traces: verified.intersection(sources))
        end

        private

        def audit_question(runner:, scope:, key:, cue:, limit:, query_terms:, **)
          codec = Legion::Gaia::Mind::RetainedQuestion
          unless cue[:status] == :current && codec.source?(source: cue[:source]) &&
                 codec.text?(text: cue[:question]) && codec.digest?(value: cue[:revision])
            return { status: :skipped, reason: :no_relevant_query }
          end

          matches = runner.retrieve_by_domain(domain_tag: cue[:source][:domain], limit: limit, **scope)
          failure = Legion::Gaia::PhaseWiring.memory_failure(result: matches)
          return failure if failure

          candidates = Legion::Gaia::PhaseWiring.memory_traces(result: matches).first(limit)
          yield candidates.size if block_given?
          query = question_query(cue: cue, terms: query_terms)
          sources = question_candidates(traces: candidates, scope: scope, key: key, query: query)
          return { status: :skipped, reason: :no_candidates } if sources.empty?

          result = runner.retrieve_ranked(trace_ids: sources.map { |row| row[:trace_id] }, **scope)
          failure = Legion::Gaia::PhaseWiring.memory_failure(result: result)
          return failure if failure

          ranked = Legion::Gaia::PhaseWiring.memory_traces(result: result).first(limit)
          selected = question_candidates(traces: ranked, scope: scope, key: key, query: query).intersection(sources)
          return { status: :skipped, reason: :no_candidates } if selected.empty?

          summarize(traces: selected).merge(
            traces: selected, question_use: { source: cue[:source], revision: cue[:revision],
                                              trace_ids: selected.map do |row|
                                                row[:trace_id]
                                              end, consumer: :memory_audit }
          )
        end

        def question_query(cue:, terms:, **)
          words = ([cue[:question]] + terms).flat_map { |text| text.downcase.scan(/[[:alnum:]]+/) }.uniq
          words.select! { |word| word.length >= Legion::Settings[:gaia][:knowledge][:min_term_length] }
          { domains: [], terms: words, exchange_ids: [], frame_ids: [] }
        end

        def question_candidates(traces:, scope:, key:, query:, **)
          matches = traces.select do |trace|
            payload = trace[:content_payload]
            next false unless payload.is_a?(Hash) && payload[:identity] == scope[:identity] &&
                              payload[:context_key] == key && trace[:partition_id] == scope[:agent_id]
            next false unless Legion::Gaia::Mind::Store.valid_id?(value: payload[:conversation_id])
            next false unless Legion::Gaia::PhaseWiring.trace_authorized?(
              trace: trace, scope: scope, context_key: key, conversation_id: payload[:conversation_id]
            )

            Legion::Gaia::PhaseWiring.relevant_trace?(trace: trace, query: query)
          end
          matches.uniq { |row| row[:trace_id] }
        end

        def supporting_traces(traces:, scope:, key:, cue:)
          matches = traces.select do |trace|
            data = trace[:content_payload]
            next false unless data.is_a?(Hash) && data[:identity] == scope[:identity] && data[:context_key] == key
            next false unless trace[:partition_id] == scope[:agent_id]
            next false unless Array(trace[:domain_tags]).include?('partner_interaction')
            next false unless trace[:origin].to_s == 'direct_experience' && trace[:trace_type].to_s == 'episodic'
            next false unless matches_turn?(data: data, cue: cue)

            Legion::Gaia::PhaseWiring.trace_authorized?(trace: trace, scope: scope, context_key: key,
                                                        conversation_id: data[:conversation_id])
          end
          matches.uniq { |trace| trace.dig(:content_payload, :event_id) }
        end

        def matches_turn?(data:, cue:)
          return false unless data[:generation] == cue[:generation] && cue[:events].include?(data[:event_id])

          thread = data.values_at(:generation, :context_key, :conversation_id)
          event = ['input', data[:conversation_id], data[:exchange_id]]
          Legion::Gaia::KeyEncoding.digests(parts: thread).include?(cue[:conversation]) &&
            Legion::Gaia::KeyEncoding.digests(parts: event).include?(data[:event_id])
        end

        def summarize(traces:)
          return { status: :skipped, reason: :no_candidates } if traces.empty?

          related = traces.combination(2).any? do |left, right|
            Legion::Gaia::PhaseWiring.related_traces?(left: left, right: right)
          end
          { success: true, count: traces.size, related: related }
        end
      end
    end
  end
end
