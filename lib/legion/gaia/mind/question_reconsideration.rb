# frozen_string_literal: true

require 'legion/gaia/dream_memory'
require 'legion/gaia/mind/retained_question'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # An existing owner wake shares one bounded local audit allowance.
      # Search terms are ephemeral; the stored receipt cannot start work.
      module QuestionReconsideration
        include Legion::Logging::Helper

        private

        def reconsider_questions(identity:, state:, context:, **)
          return unless question_reconsideration_allowed?(identity: identity) && @registry
          return if context[:pending_removals]&.any? || context[:suspended_removals]&.any?
          return unless @installation&.firmware_loaded

          entries = Legion::Gaia::Mind::RetainedQuestion.rows(context: context)
          return if entries.empty?

          runner = @registry.runner_instances_for(identity: identity)[:Memory_Traces]
          return unless runner

          remaining = Legion::Settings[:gaia][:knowledge][:memory_audit_limit].clamp(1, 100)
          pending, considered = entries.partition { |row| !row.key?(:considered_revision) }
          (pending + considered).each do |row|
            break unless remaining.positive?

            remaining = consider_question(identity: identity, state: state, context: context, row: row,
                                          runner: runner, remaining: remaining)
          end
        end

        def consider_question(identity:, state:, context:, row:, runner:, remaining:, **)
          cost = row[:source][:source_trace_ids].size
          return remaining if cost * 2 >= remaining

          partner = Legion::Gaia::Mind::Partnership.new(store: @store, state: state, context: context)
          terms = []
          cue = partner.current_question(source: row[:source]) { |rows:| terms = question_terms(rows: rows) }
          remaining -= cost
          return remaining unless cue[:status] == :current && row[:considered_revision] != cue[:revision]

          result, consumed = audit_current_question(runner: runner, identity: identity, context: context, cue: cue,
                                                    terms: terms, limit: remaining - cost)
          remaining -= consumed
          return remaining unless result[:success] == true || result.values_at(:status,
                                                                               :reason) == %i[skipped no_candidates]

          current = partner.current_question(source: row[:source])
          if current == cue
            commit_question_use(identity: identity, state: state, context: context, retained: row, cue: cue,
                                result: result)
          end
          remaining - cost
        end

        def audit_current_question(runner:, identity:, context:, cue:, terms:, limit:, **)
          count = 0
          result = Legion::Gaia::DreamMemory.audit(
            runner: runner, identity: identity, context_key: context[:key], cue: cue,
            limit: limit, query_terms: terms
          ) { |consumed| count = consumed }
          [result, [count, 1].max]
        end

        def question_terms(rows:, **)
          rows.flat_map do |row|
            payload = Legion::Gaia::Correction.screened(payload: row[:content_payload], stored: true)
            if payload.is_a?(Hash)
              payload.values_at(:content, :text, :value, :summary,
                                :corrected_constraint).grep(String)
            else
              []
            end
          end
        end

        def commit_question_use(identity:, state:, context:, retained:, cue:, result:, **)
          ids = result.dig(:question_use, :trace_ids) || []
          event = ['question_use', context[:key], cue[:revision], ids] unless ids.empty?
          @store.update(identity: identity, event: event) do |live, token|
            next { recorded: false } unless question_reconsideration_allowed?(identity: identity)
            next { recorded: false } unless live.values_at(:owner, :generation) == state.values_at(:owner, :generation)

            target = live[:contexts].find { |row| row[:key] == context[:key] }
            unless target && !target[:pending_removals]&.any? && !target[:suspended_removals]&.any?
              next { recorded: false }
            end

            rows = Legion::Gaia::Mind::RetainedQuestion.rows(context: target)
            row = rows.find { |item| item[:source] == retained[:source] }
            next { recorded: false } unless row && row.values_at(:question,
                                                                 :revision) == retained.values_at(:question, :revision)

            row[:considered_revision] = cue[:revision]
            unless ids.empty?
              row[:last_use] =
                { revision: cue[:revision], consumer: 'memory_audit', trace_ids: ids, event_id: token }
            end
            target.delete(:retained_question)
            target[:retained_questions] = rows
            { recorded: true }
          end
        end

        def question_reconsideration_allowed?(identity:, **)
          config = Legion::Settings[:gaia]
          learning = config[:learning]
          @store.current? && config[:enabled] == true && learning[:enabled] == true &&
            learning[:prepare_on_idle] == true &&
            %i[read learn].all? { |capability| @store.authorized?(identity: identity, capability: capability) }
        end
      end
    end
  end
end
