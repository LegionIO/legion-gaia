# frozen_string_literal: true

require 'timeout'
require 'legion/extensions/agentic/language/partner_insights'
require 'legion/extensions/extinction/containment'
require 'legion/gaia/version'
require 'legion/json'
require 'legion/llm'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Only the leased Executive job can supply prior decision turns.
      # Human interpretation and independent verification remain separate.
      module Reasoning
        class << self
          include Legion::Logging::Helper

          def enabled?(**)
            Legion::LLM.started? && Legion::Settings[:llm][:enabled] == true
          end

          def ask(request:, stage: nil, conversation_id: nil, exchange_id: nil, **)
            return { success: false, reason: :unavailable } unless request && enabled?

            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)
            input = request.fetch(:input)
            system = request.fetch(:system)
            schema = request.fetch(:schema)
            operation = stage || input[:stage] || :goal
            history, options = exchange(request: request, stage: stage, conversation_id: conversation_id)
            conversation_id = options[:conversation_id]
            context = "stage=#{operation} conversation_id=#{conversation_id} exchange_id=#{exchange_id}"
            message = Legion::JSON.dump(input)
            log.debug(conv_id: conversation_id, exchange_id: exchange_id) do
              "action=structured_request #{context} input_bytes=#{message.bytesize} " \
                "system_bytes=#{system.bytesize} schema_bytes=#{Legion::JSON.dump(schema).bytesize} " \
                "thinking=#{options.dig(:thinking, :enabled)} history_messages=#{history.length} input=#{message}"
            end

            # A service request uses normal routing and audit without starting
            # another human conversation or asking GAIA to advise itself.
            client = "legion-gaia/#{Legion::Gaia::VERSION}"
            log.unknown(conv_id: conversation_id, exchange_id: exchange_id) do
              "action=gaia_llm_call source=legion-gaia operation=#{operation} api=structured " \
                "input_bytes=#{message.bytesize} system_bytes=#{system.bytesize} " \
                "recent_messages=#{Array(input[:recent_turns]).size} " \
                "configured_max_output_tokens=#{Legion::Settings[:llm][:max_output_tokens]} " \
                "history_messages=#{history.length} max_tokens=#{options[:max_tokens]} " \
                "thinking=#{stage ? options[:thinking][:enabled] : :default}"
            end
            result = Legion::LLM.structured(
              messages: history + [{ role: :user, content: message }],
              system: system, schema: schema,
              tools: [], tool_choice: { mode: :none }, debate: false, **options,
              caller: { class: name, client: client, user_agent: client,
                        requested_by: { identity: 'gaia:mind', type: :service, credential: :internal } }
            )
            structured_result(result: result, started: started, context: context, conversation_id: conversation_id,
                              exchange_id: exchange_id)
          rescue Legion::LLM::Errors::InvalidRequest, Legion::LLM::Errors::InvalidRoutingContext,
                 Legion::LLM::Errors::CapabilityUnsupported
            raise
          rescue IOError, SystemCallError, Timeout::Error, Legion::JSON::ParseError, Legion::LLM::LLMError => e
            handle_exception(e, level: :warn, operation: 'gaia.mind.reason')
            { success: false, reason: e.is_a?(Timeout::Error) ? :timeout : :provider_error }
          end

          def exchange(request:, stage:, conversation_id:, **)
            options = { conversation_id: conversation_id }.compact
            if stage
              options[:thinking] = { enabled: Legion::Settings[:gaia][:learning][:conversation_thinking] }
              return [[], options]
            end
            input = request.fetch(:input)
            operation = input[:stage].to_s
            return [[], options] unless %w[research plan work verify].include?(operation)

            phase = operation == 'research' ? input[:phase] : operation
            return [[], options] if %w[plan verify].include?(operation) && !input[:observation].is_a?(Hash)

            options[:conversation_id] ||= request[:conversation_id] if request[:conversation_id]
            if %w[plan verify].include?(phase)
              validate_exchange!(request: request, operation: operation, conversation_id: options[:conversation_id])
            end
            if request.key?(:max_tokens)
              requested = request.fetch(:max_tokens)
              unless requested.is_a?(Integer) && requested.positive?
                raise ArgumentError, 'goal output limit must be a positive integer'
              end

              options[:max_tokens] = [requested, Legion::Settings[:llm][:max_output_tokens]].compact.min
            end
            [research_history(request: request, phase: phase), options]
          end
          private :exchange

          def validate_exchange!(request:, operation:, conversation_id:, **)
            id = request[:conversation_id]
            unless id.is_a?(String) && id.match?(/\A[0-9a-f]{64}\z/) && id == conversation_id
              raise ArgumentError, 'invalid research operation'
            end
            return if operation == 'research' || (request[:history].is_a?(Array) && request[:history].any?)

            raise ArgumentError, 'missing research exchange'
          end
          private :validate_exchange!

          def research_history(request:, phase:, **)
            history = request.fetch(:history, [])
            unless history.is_a?(Array) && history.size.even?
              raise ArgumentError, 'goal history must be an array of exchanges'
            end

            history.each_with_index do |turn, index|
              role = index.even? ? :user : :assistant
              valid = turn.is_a?(Hash) && turn.keys.size == 2 && turn[:role] == role &&
                      turn[:content].is_a?(String) && turn[:content].valid_encoding? && !turn[:content].strip.empty?
              raise ArgumentError, 'invalid goal decision history' unless valid

              next unless role == :user && %w[plan verify].include?(phase)

              prompt = Legion::JSON.load(turn[:content])
              unless prompt.is_a?(Hash) && prompt.values_at(:stage, :phase) == ['research', phase]
                raise ArgumentError, 'research history belongs to another stage'
              end
            end
          end
          private :research_history

          def structured_result(result:, started:, context:, conversation_id:, exchange_id:, **)
            elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - started
            unless valid_output?(result)
              log.warn("action=structured_response #{context} status=invalid_output duration_ms=#{elapsed}",
                       conv_id: conversation_id, exchange_id: exchange_id, duration_ms: elapsed)
              return { success: false, reason: :invalid_output }
            end

            log.info("action=structured_response #{context} status=ok duration_ms=#{elapsed} " \
                     "model=#{result[:model]} output_bytes=#{result[:raw]&.bytesize}",
                     conv_id: conversation_id, exchange_id: exchange_id, duration_ms: elapsed)
            { success: true, data: result[:data] }
          end
          private :structured_result

          def valid_output?(result)
            result.is_a?(Hash) && result[:valid] == true && result[:data].is_a?(Hash)
          end
          private :valid_output?

          def interpret(view:, **)
            return unless view

            reader = view.fetch(:reader)
            request = reader.request
            return { status: :ineligible } unless request
            return { status: :stale } if block_given? && !yield

            correlation = view.slice(:conversation_id, :exchange_id)
            result = ask(request: request, stage: :interpretation, **correlation)
            return { status: :offline, reason: result[:reason] } unless result[:success]

            reader.interpret(result: result)
            review = reader.review_request
            return { status: :stale } if review && block_given? && !yield

            # A reviewer can reject a proposed action but cannot add a new one.
            proof = ask(request: review, stage: :review, **correlation) if review
            turn = reader.reviewed(result: proof)
            status = proof && !proof[:success] ? :partial : :interpreted
            view.slice(:policy, :revision, :conversation, :dialogue_anchor)
                .merge(status: status, reason: proof&.dig(:reason), turn: turn)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn,
                                operation: 'gaia.mind.interpret')
            { status: :offline }
          end
        end
      end
    end
  end
end
