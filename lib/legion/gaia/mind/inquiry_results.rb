# frozen_string_literal: true

require 'legion/gaia/mind/inquiry_record'
require 'legion/gaia/mind/retained_question'
require 'legion/extensions/agentic/learning/curiosity/helpers/wonder'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Receive one actual completed native occurrence. No dispatch, polling
      # or inference occurs here; Curiosity constructs only the local record.
      module InquiryResults
        include Legion::Logging::Helper

        def retain_inquiry_result(identity:, context_key:, generation:, result:, question:, turn:, seed:, seed_origins:,
                                  source_trace_ids: [], **options)
          return inquiry_refusal(reason: :invalid_scope) unless inquiry_subject?(identity:, context_key:, generation:)

          record = Legion::Gaia::Mind::InquiryRecord.from_result(result:, question:, turn:, seed:, seed_origins:)
          return inquiry_refusal(reason: :invalid_inquiry_result) unless record
          return inquiry_refusal(reason: :invalid_source) unless inquiry_trace_ids?(ids: source_trace_ids)

          input = { identity:, key: context_key, generation:, record:, question:, source_trace_ids:,
                    options: options.slice(:domain, :salience, :information_gain) }
          state, context = inquiry_context(input:)
          return inquiry_refusal(reason: :stale_inquiry) unless context

          prior = retained_inquiry(context:, record:)
          return prior if prior

          input[:event] = ['inquiry_question', context_key, generation, record[:run_id], turn,
                           record[:request_id], record[:question_digest]]
          return inquiry_refusal(reason: :duplicate) if @store.observed?(identity:, event: input[:event])

          partner = Legion::Gaia::Mind::Partnership.new(store: @store, state:, context:)
          support = partner.current_question_support(source_trace_ids:)
          return inquiry_refusal(reason: support[:reason]) unless support[:status] == :current

          runner = @registry&.curiosity_for(identity:, context_key:, generation:)
          return inquiry_refusal(reason: :curiosity_unavailable) unless runner

          input[:context] = context
          unless support == partner.current_question_support(source_trace_ids:)
            return inquiry_refusal(reason: :source_changed)
          end

          saved = @store.update(identity:, event: input[:event]) do |live, token|
            capture_inquiry!(state: live, token:, input:, runner:)
          end
          return saved unless saved[:reason] == :duplicate

          _, current = inquiry_context(input:)
          current ? retained_inquiry(context: current, record:) || saved : inquiry_refusal(reason: :stale_inquiry)
        end

        private

        def inquiry_subject?(identity:, context_key:, generation:, **)
          codec = Legion::Gaia::Mind::RetainedQuestion
          Legion::Gaia::Mind::Store.valid_id?(value: identity) && codec.digest?(value: generation) &&
            (context_key == 'global' || codec.digest?(value: context_key))
        end

        def inquiry_refusal(reason:, **)
          { recorded: false, retained: false, reason: }
        end

        def inquiry_trace_ids?(ids:, **)
          Legion::Gaia::Mind::RetainedQuestion.ids?(ids:) &&
            ids.size <= Legion::Settings[:gaia][:knowledge][:memory_audit_limit].clamp(1, 100)
        end

        def inquiry_context(input:, **)
          return unless @store.current? && inquiry_learning?(identity: input[:identity])
          return if @installation && !Legion::Gaia.mind.equal?(self)

          state = @store.read(identity: input[:identity])
          return unless state && state[:generation] == input[:generation]

          context = state[:contexts].find { |row| row[:key] == input[:key] }
          [state, context] if context
        end

        def inquiry_learning?(identity:, **)
          config = Legion::Settings[:gaia]
          config[:enabled] == true && config[:learning][:enabled] == true &&
            %i[read learn].all? { |capability| @store.authorized?(identity:, capability:) }
        end

        def retained_inquiry(context:, record:, **)
          fields = %i[run_id turn request_id question_digest]
          row = Legion::Gaia::Mind::RetainedQuestion.rows(context:).find do |item|
            item[:inquiry]&.values_at(*fields) == record.values_at(*fields)
          end
          return unless row
          return inquiry_refusal(reason: :inquiry_source_conflict) unless row[:inquiry] == record

          { recorded: false, retained: true, source: row[:source], revision: row[:revision] }
        end

        def capture_inquiry!(state:, token:, input:, runner:, **)
          context = inquiry_capture_context(state:, input:)
          return inquiry_refusal(reason: :stale_inquiry) unless context

          prior = retained_inquiry(context:, record: input[:record])
          return prior if prior

          limit = Legion::Settings[:gaia][:knowledge][:memory_audit_limit].clamp(1, 32)
          if Legion::Gaia::Mind::RetainedQuestion.rows(context:).size >= limit
            return inquiry_refusal(reason: :question_capacity)
          end

          wonder = inquiry_wonder(runner:, input:)
          return inquiry_refusal(reason: :question_changed) unless wonder

          retained = retain_question!(state:, context:, wonder:, captured_event: token)
          unless retained&.dig(:retained)
            return inquiry_refusal(reason: retained&.fetch(:reason, :invalid_question) || :invalid_question)
          end

          row = Legion::Gaia::Mind::RetainedQuestion.rows(context:).find { |item| item[:source] == retained[:source] }
          row[:inquiry] = input[:record]
          { recorded: true, retained: true, source: row[:source], revision: row[:revision] }
        end

        def inquiry_capture_context(state:, input:, **)
          return unless state[:generation] == input[:generation]
          return unless state[:owner] == @store.owner_key(identity: input[:identity])

          context = state[:contexts].find { |row| row[:key] == input[:key] }
          context if context == input[:context] && inquiry_learning?(identity: input[:identity])
        end

        def inquiry_wonder(runner:, input:, **)
          raw = runner.generate_wonder(question: input[:question], gap_type: :unknown,
                                       source_trace_ids: input[:source_trace_ids], **input[:options])
          return unless raw[:question] == input[:question]

          score = Legion::Extensions::Agentic::Learning::Curiosity::Helpers::Wonder.score(raw).round(3)
          raw.slice(:wonder_id, :question, :domain, :source_trace_ids).merge(score:)
        end
      end
    end
  end
end
