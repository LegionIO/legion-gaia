# frozen_string_literal: true

require 'legion/gaia/mind/retained_question'
require 'legion/gaia/runner_host'
require 'legion/gaia/tracker_persistence'
require 'legion/extensions/agentic/memory/trace/runners/traces'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Resolve one exact retained source through the ordinary local reader.
      # The optional block carries current rows only for this computation.
      module QuestionSources
        include Legion::Logging::Helper

        def current_question(source:, **)
          codec = Legion::Gaia::Mind::RetainedQuestion
          return withheld_question(reason: :invalid_source) unless codec.source?(source: source)

          retained = codec.rows(context: @context).find { |row| row[:source] == source }
          return withheld_question(reason: :invalid_source) unless retained

          identity = question_identity
          return withheld_question(reason: :scope_mismatch) unless identity
          return withheld_question(reason: :source_unavailable) unless @store.current?

          traces, reason = question_traces(source: source, identity: identity)
          return withheld_question(reason: reason) if reason
          return withheld_question(reason: :source_withdrawn) if question_withdrawn?(source: source, traces: traces)
          return withheld_question(reason: :source_withdrawn) unless current_question_record?(retained: retained,
                                                                                              identity: identity)
          return withheld_question(reason: :scope_mismatch) unless question_identity == identity

          revision = @store.digest(parts: [retained[:revision], traces.map do |row|
            row.values_at(:trace_id, :content_payload)
          end])
          yield rows: traces if block_given?
          { status: :current, source: source, question: retained[:question], revision: revision,
            trace_ids: source[:source_trace_ids].dup, support: traces.empty? ? :unknown : :known }
        rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: :current_question)
          withheld_question(reason: :source_unavailable)
        end

        def current_question_support(source_trace_ids:, **)
          codec = Legion::Gaia::Mind::RetainedQuestion
          return withheld_question(reason: :invalid_source) unless codec.ids?(ids: source_trace_ids)

          identity = question_identity
          return withheld_question(reason: :scope_mismatch) unless identity
          return withheld_question(reason: :source_unavailable) unless @store.current?

          source = { source_trace_ids: source_trace_ids }
          traces, reason = question_traces(source: source, identity: identity)
          return withheld_question(reason: reason) if reason
          return withheld_question(reason: :source_withdrawn) if question_withdrawn?(source: source, traces: traces)

          current = @store.read(identity: identity)
          unless current && current.values_at(:owner, :generation) == @state.values_at(:owner, :generation) &&
                 current[:contexts].any? { |row| row[:key] == @context[:key] }
            return withheld_question(reason: :scope_mismatch)
          end

          yield rows: traces if block_given?
          revision = @store.digest(parts: traces.map { |row| row.values_at(:trace_id, :content_payload) })
          { status: :current, revision: revision, trace_ids: source_trace_ids.dup }
        end

        def question_report(**)
          entries = Legion::Gaia::Mind::RetainedQuestion.rows(context: @context)
          entries.map do |row|
            current = current_question(source: row[:source])
            next current unless current[:status] == :current

            considered = row[:considered_revision] == current[:revision]
            use = row[:last_use] if considered && row.dig(:last_use, :revision) == current[:revision]
            result = current.slice(:source, :question, :revision, :support).merge(
              considered: considered, last_use: use, consequence: :unknown
            )
            result[:inquiry] = row[:inquiry] if row.key?(:inquiry)
            result
          end
        end

        def question_fields(**)
          questions = question_report
          return {} if questions.empty?

          fields = { questions: questions }
          current = questions.reject { |row| row[:status] == :withheld }
          fields[:question] = current.first if current.one?
          fields
        end

        def question_status(question_id:, **)
          codec = Legion::Gaia::Mind::RetainedQuestion
          return { available: false, reason: :invalid_question } unless codec.question_id?(value: question_id)

          retained = codec.rows(context: @context).find { |row| row.dig(:source, :wonder_id) == question_id }
          return { available: false, reason: :not_found } unless retained

          structural = { available: true, question_id: question_id.dup.freeze,
                         retained_revision: retained[:revision].dup.freeze,
                         trace_count: retained[:source][:source_trace_ids].size }
          current = current_question(source: retained[:source])
          return structural.merge(status: :withheld, reason: current[:reason]) unless current[:status] == :current

          structural.merge(status: :current, source_revision: current[:revision], support: current[:support])
        end

        private

        def withheld_question(reason:, **)
          { status: :withheld, reason: reason }
        end

        def question_identity
          bond = Legion::Gaia::BondRegistry.all_bonds.find do |entry|
            entry[:observation_generation] == @state[:generation] &&
              @store.owner_key(identity: entry[:identity]) == @state[:owner]
          end
          identity = bond&.dig(:identity)
          identity unless identity && Legion::Gaia::BondRegistry.blocked?(identity: identity)
        end

        def current_question_record?(retained:, identity:, **)
          return false unless @store.current?

          state = @store.read(identity: identity)
          return false unless state && state.values_at(:owner, :generation) == @state.values_at(:owner, :generation)

          context = state[:contexts].find { |row| row[:key] == @context[:key] }
          context && Legion::Gaia::Mind::RetainedQuestion.rows(context: context).any? do |row|
            row.values_at(:source, :question, :revision) == retained.values_at(:source, :question, :revision)
          end
        end

        def question_traces(source:, identity:, **)
          scope = { agent_id: @store.agent_id, identity: identity }
          traces = []
          source[:source_trace_ids].each do |id|
            runner = Legion::Gaia::RunnerHost.new(
              runner_module: Legion::Extensions::Agentic::Memory::Trace::Runners::Traces, identity: identity
            )
            result = runner.trace(trace_id: id, **scope)
            return [nil, :source_unavailable] unless result.is_a?(Hash) && result[:success] != false
            return [nil, :source_withdrawn] if result[:found] == false

            trace = result[:trace]
            return [nil, :source_unavailable] unless trace.is_a?(Hash) && trace[:trace_id] == id
            return [nil, :scope_mismatch] unless question_trace_scope?(trace: trace, scope: scope)

            traces << trace
          end
          [traces, nil]
        end

        def question_trace_scope?(trace:, scope:, **)
          payload = trace[:content_payload]
          return false unless payload.is_a?(Hash) && trace[:partition_id] == scope[:agent_id]
          return false unless payload[:identity] == scope[:identity] && payload[:context_key] == @context[:key]
          return false unless Legion::Gaia::Mind::Store.valid_id?(value: payload[:conversation_id])
          return false if payload.key?(:generation) && payload[:generation] != @state[:generation]

          Legion::Gaia::PhaseWiring.trace_authorized?(trace: trace, scope: scope, context_key: @context[:key],
                                                      conversation_id: payload[:conversation_id])
        end

        def question_withdrawn?(source:, traces:, **)
          held = held_knowledge_ids
          return false if held.empty?

          evidence = knowledge.values_at(:facts, :hypotheses).flatten.select { |row| held.include?(row[:id]) }
                              .flat_map { |row| row[:evidence_ids] }
          roots = source[:source_trace_ids] + traces.filter_map { |row| row.dig(:content_payload, :event_id) }
          roots.intersect?(held | evidence)
        end
      end
    end
  end
end
