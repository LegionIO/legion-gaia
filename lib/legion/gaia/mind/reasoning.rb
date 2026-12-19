# frozen_string_literal: true

require 'timeout'
require 'legion/extensions/agentic/language/partner_insights'
require 'legion/extensions/extinction/containment'
require 'legion/gaia/tracker_persistence'
require 'legion/gaia/version'
require 'legion/json'
require 'legion/llm'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # No message body is kept across turns. The LLM library is required,
      # while providers can be disabled, busy or unavailable.
      module Reasoning
        class << self
          include Legion::Logging::Helper

          def enabled?(**)
            Legion::LLM.started? && Legion::Settings[:llm][:enabled] == true
          end

          def ask(request:, **)
            return { success: false, reason: :unavailable } unless request && enabled?
            return { success: false, reason: :busy } if Legion::Gaia::TrackerPersistence.write_lock.mon_owned?

            # A service request uses normal routing and audit without starting
            # another human conversation or asking GAIA to advise itself.
            client = "legion-gaia/#{Legion::Gaia::VERSION}"
            result = Legion::LLM.structured(
              messages: [{ role: :user, content: Legion::JSON.dump(request.fetch(:input)) }],
              system: request.fetch(:system), schema: request.fetch(:schema),
              tools: [], tool_choice: { mode: :none }, debate: false,
              caller: { class: name, client: client, user_agent: client,
                        requested_by: { identity: 'gaia:mind', type: :service, credential: :internal } }
            )
            unless result.is_a?(Hash) && result[:valid] == true && result[:data].is_a?(Hash)
              return { success: false, reason: :invalid_output }
            end

            { success: true, data: result[:data] }
          rescue Legion::LLM::Errors::InvalidRequest, Legion::LLM::Errors::InvalidRoutingContext,
                 Legion::LLM::Errors::CapabilityUnsupported
            raise
          rescue IOError, SystemCallError, Timeout::Error, Legion::JSON::ParseError, Legion::LLM::LLMError => e
            handle_exception(e, level: :warn, operation: 'gaia.mind.reason')
            { success: false, reason: e.is_a?(Timeout::Error) ? :timeout : :provider_error }
          end

          def interpret(view:, **)
            return unless view

            reader = view.fetch(:reader)
            request = reader.request
            return { status: :ineligible } unless request

            result = ask(request: request)
            return { status: :offline, reason: result[:reason] } unless result[:success]

            reader.interpret(result: result)
            review = reader.review_request
            return { status: :stale } if review && block_given? && !yield

            # A reviewer can reject a proposed action but cannot add a new one.
            proof = ask(request: review) if review
            turn = reader.reviewed(result: proof)
            status = proof && !proof[:success] ? :partial : :interpreted
            view.slice(:policy, :revision, :conversation).merge(status: status, reason: proof&.dig(:reason), turn: turn)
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
