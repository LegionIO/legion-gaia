# frozen_string_literal: true

require 'securerandom'
require 'timeout'
require 'legion/extensions/agentic/language/partner_insights'
require 'legion/extensions/extinction/containment'
require 'legion/gaia/mind/turn_review'
require 'legion/gaia/version'
require 'legion/json'
require 'legion/llm'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Only the leased Executive job can supply prior decision turns.
      # Human interpretation and independent verification remain separate.
      # rubocop:disable-next Metrics/ModuleLength
      module Reasoning
        PURPOSE = {
          'interpretation' => :interpret_human_turn, 'review' => :check_proposed_changes,
          'plan' => :plan_goal, 'work' => :draft_artifact, 'verify' => :verify_artifact,
          'research' => :select_tool
        }.freeze

        class << self
          include Legion::Logging::Helper

          def enabled?(**)
            Legion::LLM.started? && Legion::Settings[:llm][:enabled] == true
          end

          # rubocop:disable Metrics/AbcSize
          def ask(request:, stage: nil, conversation_id: nil, exchange_id: nil, **)
            return { success: false, reason: :unavailable } unless request && enabled?

            input, system, schema = request.fetch_values(:input, :system, :schema)
            operation = stage || input[:stage] || :goal
            api = %i[interpretation review].include?(stage&.to_sym) ? :chat : :structured
            history, options = exchange(request:, stage:, conversation_id:)
            conversation_id = options[:conversation_id]
            context = "stage=#{operation} conversation_id=#{conversation_id} exchange_id=#{exchange_id}"
            message = Legion::JSON.dump(input)
            log.debug(conv_id: conversation_id, exchange_id: exchange_id) do
              "action=typed_request api=#{api} #{context} input_bytes=#{message.bytesize} " \
                "system_bytes=#{system.bytesize} schema_bytes=#{Legion::JSON.dump(schema).bytesize} " \
                "thinking=#{options.dig(:thinking, :enabled)} history_messages=#{history.length} input=#{message}"
            end

            # Bare planning and verification have no human conversation ID.
            # This correlation stays local to the log, outside the model input.
            call = "source=legion-gaia operation=#{operation} api=#{api} call_id=#{SecureRandom.hex(12)} #{context}"
            client = "legion-gaia/#{Legion::Gaia::VERSION}"
            log.unknown(conv_id: conversation_id, exchange_id: exchange_id) do
              "action=gaia_llm_call #{call} status=starting #{request_details(input:, operation:, options:)} " \
                "input_bytes=#{message.bytesize} system_bytes=#{system.bytesize} history_messages=#{history.length}"
            end
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)
            caller = { class: name, client: client, user_agent: client,
                       requested_by: { identity: 'gaia:mind', type: :service, credential: :internal } }
            result = if api == :chat
                       response = Legion::LLM.chat(
                         messages: history + [{ role: :user, content: message }],
                         system: chat_system(system:, schema:), debate: false, **options, caller:
                       )
                       chat_result(response:, schema:)
                     else
                       Legion::LLM.structured(
                         messages: history + [{ role: :user, content: message }],
                         system: system, schema: schema, include_metadata: true,
                         debate: false, **options, caller:
                       )
                     end
            outcome = typed_result(result:, api:, started:, context:, conversation_id:, exchange_id:)
          rescue Legion::LLM::Errors::InvalidRequest, Legion::LLM::Errors::InvalidRoutingContext,
                 Legion::LLM::Errors::CapabilityUnsupported
            raise
          rescue IOError, SystemCallError, Timeout::Error, Legion::JSON::ParseError, Legion::LLM::LLMError => e
            handle_exception(e, level: :warn, operation: 'gaia.mind.reason')
            outcome = { success: false, reason: e.is_a?(Timeout::Error) ? :timeout : :provider_error }
          ensure
            if started
              elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - started
              log.unknown(conv_id: conversation_id, exchange_id: exchange_id, duration_ms: elapsed) do
                "action=gaia_llm_result #{call} duration_ms=#{elapsed} #{result_details(result:, outcome:, input:)}"
              end
            end
          end

          # rubocop:enable Metrics/AbcSize
          def request_details(input:, operation:, options:, **)
            added = input.except(:stage, :phase, :purpose, :human).filter_map do |key, value|
              key if value && value != [] && value != {}
            end
            thinking = options.key?(:thinking) ? options[:thinking][:enabled] : :default
            sources = Array(input.dig(:observation, :sources)).size
            "purpose=#{input[:purpose] || PURPOSE.fetch(operation.to_s, :goal)} phase=#{input[:phase] || operation} " \
              "added=#{added.empty? ? :none : added.join(',')} recent_messages=#{Array(input[:recent_turns]).size} " \
              "prior_items=#{Array(input[:prior]).size} tool_sources=#{sources} " \
              "available=#{Array(input[:available]).size} " \
              "configured_max_output_tokens=#{Legion::Settings[:llm][:max_output_tokens]} " \
              "max_tokens=#{options[:max_tokens] || :default} thinking=#{thinking} " \
              "requested_thinking_budget=#{options.dig(:thinking, :budget) || :unset}"
          end
          private :request_details

          def result_details(result:, outcome:, input:, **)
            result = {} unless result.is_a?(Hash)
            meta = result[:metadata] || {}
            routing = meta[:routing] || {}
            success = outcome&.dig(:success) == true
            status = success ? :ok : outcome&.dig(:reason) || :raised
            data = success ? outcome.fetch(:data) : {}
            "status=#{status} success=#{success} stop_reason=#{meta.dig(:stop, :reason) || :unreported} " \
              "service_request_id=#{meta[:request_id]} service_conversation_id=#{meta[:conversation_id]} " \
              "provider=#{routing[:provider]} instance=#{routing[:instance]} " \
              "model=#{routing[:model] || result[:model]} #{usage_details(meta:, result:)} " \
              "result=#{data.empty? ? :none : data.keys.join(',')} #{proposals(input:, data:)}"
          end
          private :result_details

          def usage_details(meta:, result:, **)
            tokens = meta[:tokens] || {}
            limits = meta[:output_limit] || {}
            bytes = result[:raw].bytesize if result[:raw].is_a?(String)
            usage = %i[input output thinking total cache_read cache_write].map do |key|
              "#{key}_tokens=#{tokens[key] || :unreported}"
            end
            "requested_max_tokens=#{limits[:requested_max_tokens] || :unreported} " \
              "effective_max_tokens=#{limits[:effective_max_tokens] || :unreported} " \
              "output_bytes=#{bytes || :unreported} #{usage.join(' ')}"
          end
          private :usage_details

          # Report the specific proposal, without treating it as an applied
          # tool choice, reviewed evidence or successfully delivered answer.
          def proposals(input:, data:, **)
            fields = data.filter_map { |field, value| "#{field}=#{value.length}" if value.is_a?(Array) }
            if input[:stage] == 'research' && data.key?(:action)
              allowed = data[:action] == 'done' || Array(input[:available]).include?(data[:action])
              fields << "proposed_action=#{allowed ? data[:action] : :unavailable}"
            end
            fields << "proposed_pass=#{data[:passed]}" if [true, false].include?(data[:passed])
            fields << "direction_proposed=#{data[:direction].is_a?(Hash)}" if data.key?(:direction)
            fields.join(' ')
          end
          private :proposals

          def exchange(request:, stage:, conversation_id:, **)
            options = { conversation_id: conversation_id }.compact
            if stage
              policy = Legion::Settings[:gaia][:learning]
              enabled = policy.fetch(:conversation_thinking)
              active = enabled && %w[interpretation review].include?(stage.to_s)
              options[:thinking] = { enabled:, budget: active ? policy[:conversation_thinking_budget] : nil }.compact
              return [[], options]
            end
            input = request.fetch(:input)
            operation = input[:stage].to_s
            return [[], options] unless %w[research plan work verify].include?(operation)

            phase = operation == 'research' ? input[:phase] : operation
            return [[], options] if %w[plan verify].include?(operation) && !input[:observation].is_a?(Hash)

            # The selector must return a complete action and question. Keep
            # reasoning available for the plan, work product and verification.
            options[:thinking] = { enabled: false } if operation == 'research'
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

          def typed_result(result:, api:, started:, context:, conversation_id:, exchange_id:, **)
            elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - started
            unless valid_output?(result)
              log.warn("action=typed_response api=#{api} #{context} status=invalid_output duration_ms=#{elapsed}",
                       conv_id: conversation_id, exchange_id: exchange_id, duration_ms: elapsed)
              return { success: false, reason: :invalid_output }
            end

            model = result.dig(:metadata, :routing, :model) || result[:model]
            log.info("action=typed_response api=#{api} #{context} status=ok duration_ms=#{elapsed} " \
                     "model=#{model} output_bytes=#{result[:raw]&.bytesize}",
                     conv_id: conversation_id, exchange_id: exchange_id, duration_ms: elapsed)
            { success: true, data: result[:data] }
          end
          private :typed_result

          def valid_output?(result)
            result.is_a?(Hash) && result[:valid] == true && result[:data].is_a?(Hash)
          end
          private :valid_output?

          # Interpretation and review use the ordinary chat route. The schema
          # remains a local admission contract: no provider-native structured
          # output capability is requested, and malformed text is not learned.
          def chat_system(system:, schema:, **)
            "#{system}\n\nReturn only one JSON object, with no Markdown or commentary. It must satisfy this schema:\n" \
              "#{Legion::JSON.dump(schema)}"
          end
          private :chat_system

          def chat_result(response:, schema:, **)
            raw = nil
            metadata = nil
            raw = response.message[:content] if response.respond_to?(:message) && response.message.is_a?(Hash)
            if response.respond_to?(:request_id)
              metadata = { request_id: response.request_id, conversation_id: response.conversation_id,
                           stop: response.stop, routing: response.routing, tokens: response.tokens }
            end
            return { valid: false, raw:, metadata: } unless raw.is_a?(String) && raw.valid_encoding?

            data = Legion::JSON.load(raw)
            return { valid: false, raw:, metadata: } unless partner_schema_valid?(schema:, value: data)

            { valid: true, data:, raw:, metadata: }
          rescue Legion::JSON::ParseError
            { valid: false, raw:, metadata: }
          end
          private :chat_result

          # These are the only schema constructs emitted by PartnerInsights
          # and PartnerReview. Keep this boundary closed rather than accepting
          # a provider-parsed result or depending on a transitive validator.
          def partner_schema_valid?(schema:, value:, **)
            return false unless schema.is_a?(Hash)

            case contract_value(schema:, name: :type).to_s
            when 'object' then partner_object_valid?(schema:, value:)
            when 'array' then partner_array_valid?(schema:, value:)
            when 'string' then partner_string_valid?(schema:, value:)
            when 'number' then value.is_a?(Numeric) && value.finite?
            when 'boolean' then [true, false].include?(value)
            else false
            end
          end
          private :partner_schema_valid?

          def partner_object_valid?(schema:, value:, **)
            return false unless value.is_a?(Hash)

            properties = contract_value(schema:, name: :properties)
            return false unless properties.is_a?(Hash) && contract_value(schema:, name: :additionalProperties) == false
            return false unless Array(contract_value(schema:, name: :required)).all? do |field|
              value.key?(field.to_sym) || value.key?(field.to_s)
            end
            return false unless (value.keys.map(&:to_s) - properties.keys.map(&:to_s)).empty?

            properties.all? do |field, nested|
              key = field.to_sym
              !value.key?(key) || partner_schema_valid?(schema: nested, value: value[key])
            end
          end
          private :partner_object_valid?

          def partner_array_valid?(schema:, value:, **)
            return false unless value.is_a?(Array)

            minimum = contract_value(schema:, name: :minItems)
            maximum = contract_value(schema:, name: :maxItems)
            return false if minimum && value.size < minimum
            return false if maximum && value.size > maximum

            items = contract_value(schema:, name: :items)
            items.is_a?(Hash) && value.all? { |item| partner_schema_valid?(schema: items, value: item) }
          end
          private :partner_array_valid?

          def partner_string_valid?(schema:, value:, **)
            return false unless value.is_a?(String) && value.valid_encoding?

            maximum = contract_value(schema:, name: :maxLength)
            enum = contract_value(schema:, name: :enum)
            (!maximum || value.length <= maximum) && (!enum || enum.include?(value))
          end
          private :partner_string_valid?

          def contract_value(schema:, name:, **)
            return schema[name] if schema.key?(name)

            schema[name.to_s]
          end
          private :contract_value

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
            reading = Legion::Gaia::Mind::TurnReview.read(view:, result:, review:)
            return { status: :stale } if review && block_given? && !(reading ? yield(reading) : yield)

            # A reviewer can reject a proposed action but cannot add a new one.
            proof = ask(request: review, stage: :review, **correlation) if review
            Legion::Gaia::Mind::TurnReview.result(view:, review:, proof:, reading:)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: 'gaia.mind.interpret')
            { status: :offline }
          end
        end
      end
    end
  end
end
