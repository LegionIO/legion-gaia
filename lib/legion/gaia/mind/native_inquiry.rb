# frozen_string_literal: true

require 'legion/gaia/mind/inquiry_record'
require 'legion/gaia/mind/retained_question'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # The existing off-tick dream lease owns one optional native conversation.
      # A durable attempt marker prevents a second paid call after uncertain work.
      module NativeInquiry
        include Legion::Logging::Helper

        private

        def run_native_inquiry(task:, context:, operation_id:, **)
          selected = context.dig(:dream, :conversation)
          return unless selected

          result = call_native_converse(task: task, context: context, selected: selected, operation_id: operation_id)
          retain_native_result(task: task, context: context, selected: selected, result: result) if result
        end

        def call_native_converse(task:, context:, selected:, operation_id:, **)
          unless defined?(Legion::Extensions::Llm::Plexus::Runners::Converse)
            return unless Gem.loaded_specs.key?('lex-llm-plexus')

            require 'legion/extensions/llm/plexus'
          end
          return unless Legion::Extensions::Llm::Plexus.settings[:enabled] == true
          return unless current_dream_context(task: task) == context
          return unless record_inquiry_attempt?(task: task, context: context, selected: selected)
          return unless current_dream_context(task: task) == context

          Legion::Extensions::Llm::Plexus::Runners::Converse.converse(
            seed: selected[:seed], participants: selected[:participants], fleet: false,
            server_context: { identity: { type: :service, identity: 'gaia:mind', credential: :internal },
                              conversation_id: operation_id }
          )
        end

        def retain_native_result(task:, context:, selected:, result:, **)
          return unless result.is_a?(Hash) && result[:success] == true && result[:status].to_s == 'completed'
          return unless current_dream_context(task: task) == context

          turn = result[:transcript]&.size
          content = result.dig(:transcript, -1, :content)
          question = native_question(content: content)
          return unless question && turn
          return if selected[:seed].include?(question)

          state = @mind_store.read(identity: task[:identity])
          return unless state

          retained = with_mind(task[:identity], { recorded: false }, :learn) do |active|
            active.retain_inquiry_result(
              identity: task[:identity], context_key: task[:context_key], generation: state[:generation],
              result: result, question: question, turn: turn, seed: selected[:seed],
              seed_origins: selected[:seed_origins], source_trace_ids: selected[:source_trace_ids]
            )
          end
          log.info("[gaia] action=retain_native_inquiry status=#{retained[:retained] ? :retained : :withheld} " \
                   "reason=#{retained[:reason] || :none}")
          retained
        end

        def record_inquiry_attempt?(task:, context:, selected:, **)
          state = @mind_store.read(identity: task[:identity])
          return false unless state && state[:owner] == @mind_store.owner_key(identity: task[:identity])

          row = state[:contexts].find { |item| item[:key] == task[:context_key] }
          return false unless row

          event = ['inquiry_attempt', task[:context_key], state[:generation], selected[:seed_revision]]
          return false if @mind_store.observed?(identity: task[:identity], event: event)

          attempt = @mind_store.update(identity: task[:identity], event: event) do |live, _|
            current = live[:contexts].find { |item| item[:key] == task[:context_key] }
            if live.values_at(:owner, :generation) != state.values_at(:owner, :generation) || current != row
              next { recorded: false, reason: :stale_inquiry }
            end

            { recorded: true }
          end
          attempt[:recorded] == true && current_dream_context(task: task) == context
        end

        def native_question(content:, **)
          return unless content.is_a?(String) && content.valid_encoding?

          question = content.scan(/[^\n.!?]*\?/u).last&.strip
          question if Legion::Gaia::Mind::RetainedQuestion.text?(text: question)
        end
      end
    end
  end
end
