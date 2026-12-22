# frozen_string_literal: true

require 'legion/gaia/phase_wiring'
require 'legion/logging/helper'
require 'legion/gaia/tracker_persistence'

module Legion
  module Gaia
    # H6 — prediction pre-staging with emotional modulation (§12.8).
    #
    # Reads pending predictions from the current human's live inference runner.
    # Actionable predictions (confidence >= threshold) trigger pre-staged RAG retrieval,
    # capped at 25% of total entries by default.
    #
    # Emotional modulation: negative-valence anticipations defer when the partner's affect
    # baseline is low.
    #
    # Entropy guard: no resolution under high identity entropy (consistent with H2).
    module Anticipation
      class << self
        include Legion::Logging::Helper
      end

      module_function

      # Build anticipation context for advisory.
      #
      # @param identity [String] partner identity
      # @param context [Hash] current request context, e.g. { rag_entry_count:, entropy: }
      # @return [Hash, nil]
      #   { prediction_id:, content:, confidence:, pre_staged: [...] }
      #   nil when no runner is wired or no predictions are actionable
      def build(identity:, context:, **)
        return nil if identity.to_s.empty?
        return nil if Legion::Gaia::BondRegistry.blocked?(identity: identity)

        runner = inference_runner(identity: identity)
        return nil unless runner

        best = actionable_prediction(runner: runner, identity: identity, conversation_id: context[:conversation_id],
                                     context_key: context[:context_key])
        return nil unless best

        # Emotional modulation: defer negative-valence anticipation when affect baseline is low
        if deferred?(identity: identity, anticipation: best)
          log.info('[anticipation] action=defer reason=emotional_state')
          return nil
        end

        pre_staged = build_prestaged(context: context, prediction: best)

        log.info("[anticipation] action=build pre_staged=#{pre_staged.size}")

        {
          prediction_id: best[:prediction_id],
          content: 'An earlier prediction is awaiting confirmation.',
          confidence: best[:confidence].to_f,
          pre_staged: pre_staged
        }
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.anticipation.build')
        nil
      end

      def actionable_prediction(runner:, identity:, conversation_id:, context_key: nil, **)
        scope = Legion::Gaia::PhaseWiring.private_runner_scope(identity: identity)
        return unless scope && Legion::Gaia::PhaseWiring.scoped_runner_api?(runner: runner,
                                                                            methods: [:pending_predictions])

        result = runner.pending_predictions(identity: scope[:identity], agent_id: scope[:agent_id])
        policy = Legion::Settings[:gaia][:anticipation]
        actionable = Array(result[:predictions]).first(policy[:max_predictions]).select do |prediction|
          prediction_matches?(prediction: prediction, scope: scope, conversation_id: conversation_id,
                              context_key: context_key) && prediction[:status].to_s == 'pending' &&
            prediction[:confidence].to_f >= policy[:actionable_threshold]
        end
        actionable.max_by { |prediction| prediction[:confidence].to_f }
      end

      # Require a specific observed outcome. A reply resembling a description
      # is insufficient to establish whether the forecast was accurate.
      def resolve(identity:, prediction_id:, actual:, conversation_id: nil, context_key: nil, **)
        scope = Legion::Gaia::PhaseWiring.private_runner_scope(identity: identity)
        return unless scope

        if high_entropy?(identity: identity, conversation_id: conversation_id, context_key: context_key)
          return { resolved: false, reason: :high_entropy, prediction_id: prediction_id }
        end

        runner = inference_runner(identity: identity)
        return unless runner
        unless Legion::Gaia::PhaseWiring.scoped_runner_api?(runner: runner,
                                                            methods: %i[prediction resolve_prediction])
          return { resolved: false, reason: :identity_scope_unsupported }
        end

        found = runner.prediction(prediction_id: prediction_id, identity: scope[:identity], agent_id: scope[:agent_id])
        return { resolved: false, reason: :not_found } unless found[:found]

        prediction = found[:prediction]
        unless prediction_matches?(prediction: prediction, scope: scope, conversation_id: conversation_id,
                                   context_key: context_key) && prediction[:prediction_id] == prediction_id
          return { resolved: false, reason: :not_found }
        end
        return { resolved: false, reason: :already_resolved } unless prediction[:status].to_s == 'pending'

        grade_prediction(prediction: prediction, runner: runner, scope: scope, actual: actual)
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.anticipation.resolve')
        nil
      end

      # Check if an anticipation should be deferred due to emotional state.
      #
      # Deferred when the anticipation has negative emotional context AND the partner's
      # current affect baseline is low (§12.8 emotional modulation).
      #
      # @param identity [String] partner identity
      # @param anticipation [Hash] prediction entry with optional :emotional_context
      # @return [Boolean]
      def deferred?(identity:, anticipation:, **)
        return false unless anticipation.is_a?(Hash)

        anticipation_valence = extract_valence(anticipation: anticipation)
        return false unless anticipation_valence < 0.0

        affect_baseline_low?(identity: identity.to_s)
      end

      def inference_runner(identity:, **)
        Legion::Gaia.registry&.runner_instances_for(identity: identity.to_s)&.dig(:Prediction_Prediction)
      end

      # Limit pre-staged entries to the configured fraction of the current context.
      def build_prestaged(context:, prediction:, **)
        return [] unless context.is_a?(Hash)

        rag_count = context[:rag_entry_count].to_i
        return [] if rag_count.zero?

        policy = Legion::Settings[:gaia][:anticipation]
        cap = (rag_count * policy[:prestage_ratio]).floor.clamp(0, policy[:max_prestaged])
        prediction_context = prediction[:context]
        return [] unless prediction_context.is_a?(Hash) && prediction_context[:pre_stage_entries].is_a?(Array)

        prediction_context[:pre_stage_entries].first(cap).filter_map do |entry|
          next unless entry.is_a?(Hash)
          next unless entry[:id].is_a?(Integer) || entry[:id].to_s.match?(/\A[a-zA-Z0-9_-]{1,64}\z/)

          entry.slice(:id)
        end
      end

      def grade_prediction(prediction:, runner:, scope:, actual:, **)
        claim = prediction.dig(:context, :prediction_claim)
        unless claim.is_a?(Hash) && Legion::Gaia::PhaseWiring.comparable_outcome?(value: claim[:expected_outcome]) &&
               Legion::Gaia::PhaseWiring.comparable_outcome?(value: actual)
          return { resolved: false, reason: :ungraded }
        end

        observed = Legion::Gaia::PhaseWiring.prediction_value(value: actual,
                                                              exchange_id: prediction.dig(:context, :exchange_id))
        outcome = claim[:expected_outcome] == observed ? :correct : :incorrect
        result = runner.resolve_prediction(prediction_id: prediction[:prediction_id], outcome: outcome,
                                           actual: observed, identity: scope[:identity], agent_id: scope[:agent_id])
        result.slice(:resolved, :prediction_id, :outcome, :reason)
      end

      # The live social runner holds the partner's current perspective.
      def affect_baseline_low?(identity:, **)
        runners = Legion::Gaia.registry&.runner_instances_for(identity: identity.to_s) || {}
        runner = runners[:Social_TheoryOfMind] || runners[:Empathy_Empathy]
        return false unless runner

        result = runner.perspective_take(agent_id: identity.to_s)
        return false unless result.is_a?(Hash)

        state = result.dig(:model, :emotional_state)
        negative_states = %w[stressed anxious frustrated overwhelmed sad]
        negative_states.include?(state.to_s)
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.anticipation.affect_baseline_low')
        false
      end

      def extract_valence(anticipation:, **)
        ctx = anticipation[:emotional_context]
        if ctx.is_a?(Hash)
          ctx[:valence].to_f
        elsif ctx.is_a?(Numeric)
          ctx.to_f
        else
          0.0
        end
      end

      def high_entropy?(identity:, conversation_id: nil, context_key: nil, **)
        tick = Legion::Gaia.tick_result_for(identity: identity, conversation_id: conversation_id,
                                            context_key: context_key)
        result = tick&.dig(:results, :identity_entropy_check)
        return false unless result.is_a?(Hash)
        return true if result[:status] == :failed
        return false unless Legion::Gaia::PhaseWiring.meaningful_result?(result: result)

        threshold = Legion::Settings[:gaia][:identity][:high_entropy_threshold]
        result[:entropy].to_f >= threshold
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.anticipation.high_entropy')
        true
      end

      def prediction_matches?(prediction:, scope:, conversation_id:, context_key:, **)
        return false unless prediction.is_a?(Hash)
        return false unless Legion::Gaia::Mind::Store.valid_id?(value: conversation_id)
        return false if prediction[:identity] && prediction[:identity] != scope[:identity]
        return false if prediction[:agent_id] && prediction[:agent_id] != scope[:agent_id]

        context = prediction[:context]
        return false unless context.is_a?(Hash) && context[:conversation_id] == conversation_id

        (context[:context_key] || 'global') == (context_key || 'global')
      end
    end
  end
end
