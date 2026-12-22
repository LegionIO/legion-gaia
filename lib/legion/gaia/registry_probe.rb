# frozen_string_literal: true

require 'legion/gaia/phase_wiring'
require 'legion/gaia/runner_host'
require 'legion/logging/helper'
require 'legion/settings'

module Legion
  module Gaia
    # Growth can measure a registered contract. It receives neither a live
    # runner nor a switch that changes the schedule or phase mappings.
    module RegistryProbe
      include Legion::Logging::Helper

      def isolated_phase_probe(phase:, run:, **)
        return unless phase == :sensory_processing && [true, false].include?(run)

        host = demonstrated_attention
        return unless host

        mapping = Legion::Gaia::PhaseWiring::PHASE_MAP.fetch(:sensory_processing)
        contract = mapping.merge(phase: :sensory_processing, extension_name: 'lex-agentic-attention')
        return contract unless run

        success = attention_verified?(mapping: mapping)
        contract.merge(result: { success: success }) if host.equal?(demonstrated_attention)
      end

      private

      def demonstrated_attention
        return unless growth_enabled?

        @mutex.synchronize do
          next unless @discovered && @phase_handlers[:sensory_processing] && @runner_instances[:Tick_Orchestrator]
          next unless @discovery.dig(:Attention_Attention, :loaded)

          host = @runner_instances[:Attention_Attention]
          next unless attention_provider?(host: host)

          observed = @capabilities.dig(nil, :sensory_processing)
          next unless observed

          status = capability_state(phase: :sensory_processing, loaded: true, observation: observed,
                                    enabled: [], requested: [])
          host if status[:ready]
        end
      end

      def growth_enabled?
        return false unless Legion::Gaia.started? && !Legion::Gaia.router_mode?
        return false unless Legion::Settings[:gaia][:enabled] == true

        extensions = Legion::Settings[:extensions]
        return false unless extensions[:tick][:enabled] == true && extensions[:mind_growth][:enabled] == true
        return false if Array(extensions[:blocked]).intersect?(%w[lex-agentic-attention lex-tick lex-mind-growth])

        agentic = extensions[:agentic]
        return false if agentic[:attention][:enabled] == false
        return false if Array(agentic[:blocked]).any? { |pattern| File.fnmatch?(pattern, 'lex-agentic-attention') }

        agentic[:allowed].nil? || Array(agentic[:allowed]).any? do |pattern|
          File.fnmatch?(pattern, 'lex-agentic-attention')
        end
      end

      def attention_provider?(host:)
        return false unless host.is_a?(Legion::Gaia::RunnerHost) && host.identity.nil?
        # Discovery can select an operator-supplied alternative. Do not load
        # a runner or invoke the alternative to test an unsupported contract.
        unless host.runner_module.name == 'Legion::Extensions::Agentic::Attention::Focus::Runners::Attention'
          return false
        end

        host.runner_module.equal?(Legion::Extensions::Agentic::Attention::Focus::Runners::Attention) &&
          host.supports_keyword?(method_name: :filter_signals, keyword: :signals)
      end

      def attention_verified?(mapping:)
        receiver = Legion::Gaia::RunnerHost.new(
          runner_module: Legion::Extensions::Agentic::Attention::Focus::Runners::Attention
        )
        handler = Legion::Gaia::PhaseWiring.build_phase_handler(
          phase: :sensory_processing, value: mapping, runner_instances: { Attention_Attention: receiver }
        )
        sample = { source_type: :ambient, value: 'Synthetic attention check', salience: 1.0 }
        result = handler.call(state: {}, signals: [sample], prior_results: {})
        return false unless Legion::Gaia::PhaseWiring.meaningful_result?(result: result)

        filtered = result[:filtered]
        return false unless filtered.is_a?(Array) && filtered.size == 1 && filtered.first.is_a?(Hash)

        filtered.first.slice(*sample.keys) == sample
      end
    end
  end
end
