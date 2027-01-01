# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    module Settings
      extend Legion::Logging::Helper

      module_function

      # Normalize startup values once, after Legion::Settings has registered
      # defaults and merged operator configuration. Never rewrite an overlay
      # or mutate nested hashes supplied by a caller.
      def normalize!(values:, **)
        validate!(values: values)
        defaults = default
        shutdown = values[:shutdown].is_a?(Hash) ? values[:shutdown] : {}
        values[:shutdown] = defaults[:shutdown].to_h do |key, fallback|
          candidate = Float(shutdown[key], exception: false)
          [key, candidate&.finite? && candidate.positive? ? candidate : fallback]
        end
        limit = values[:pipeline_observation]
        unless limit.is_a?(Hash) && limit[:max_tracked].is_a?(Integer) && limit[:max_tracked].positive?
          values[:pipeline_observation] = defaults[:pipeline_observation]
        end
        nil
      end

      def validate!(values:, **)
        raise ArgumentError, 'gaia must be a hash' unless values.is_a?(Hash)
        raise ArgumentError, 'gaia.enabled must be boolean' unless [true, false].include?(values[:enabled])

        validate_learning!(values[:learning])
        validate_behavior!(policy: values[:behavior])
        validate_tick!(values[:tick])
        validate_knowledge!(values[:knowledge])
        validate_context!(values)
        limits!(values[:persistence], flush_interval: 1.., follow_up_threads: 0..MIND_RECORD_LIMIT,
                                      follow_up_episodes: 0..MIND_RECORD_LIMIT)
        validate_channels!(policy: values[:channels])
        limits!(values[:gut], correction_trace_limit: 0..100, synapse_limit: 0..128)
        validate_partner!(policy: values[:partner])
        limits!(values[:absence], min_intervals: 2.., cooldown: 0.., pattern_cache_ttl: 0..)
        limits!(values[:absence], missed_checks: 1..) unless values[:absence][:missed_checks].nil?
        raise ArgumentError, 'gaia.absence.enabled must be boolean' unless [true,
                                                                            false].include?(values[:absence][:enabled])

        fraction!(values[:absence], :salience)
        validate_notifications!(policy: values[:notifications])
        limits!(values[:proactive], max_per_day: 0.., min_interval: 0.., ignore_cooldown: 0.., max_pending: 0..)
        nil
      end

      def validate_notifications!(policy:, **)
        limits!(policy, presence_ttl: 0.., delay_queue_max: 0.., max_delay: 0.., max_pending_per_owner: 0..,
                        idle_window: 1..)
        fraction!(policy, :threshold_modifier)
        %i[priority_values behavioral_thresholds].each do |key|
          values = policy[key]
          raise ArgumentError, "gaia.notifications.#{key} must be a hash" unless values.is_a?(Hash)

          %i[critical urgent normal low ambient].each { |priority| fraction!(values, priority) }
        end
        nil
      end

      def validate_context!(values)
        limits!(values[:partner_model], max_slots: 0.., max_candidates: 1..128)
        sources = values[:partner_model][:source_confidence]
        raise ArgumentError, 'invalid gaia.partner_model.source_confidence' unless sources.is_a?(Hash)

        %i[explicit preference_learning llm_inference observation].each { |key| fraction!(sources, key) }
        limits!(values[:advisory], max_content_length: 1..1024, max_tick_items: 1..20,
                                   max_tool_hints: 1..5, max_tool_predictions: 0..10, max_growth_frames: 1..5,
                                   early_imprint_observations: 0..)
        fraction!(values[:advisory], :min_tool_confidence)
        limits!(values[:anticipation], max_predictions: 1..100, max_prestaged: 0..20)
        fraction!(values[:anticipation], :actionable_threshold)
        fraction!(values[:anticipation], :prestage_ratio)
        limits!(values[:output], mobile_max_length: 1.., teams_desktop_max_length: 1..,
                                 slack_max_length: 1.., voice_max_length: 1..)
        return if [true, false].include?(values[:output][:suggest_channel_switch])

        raise ArgumentError, 'gaia.output.suggest_channel_switch must be boolean'
      end
      private_class_method :validate_context!

      # Snapshot formats keep their hard bounds. Operators can narrow how much
      # evidence a decision uses without rewriting an existing relationship.
      def validate_learning!(policy)
        unless policy.is_a?(Hash) && %i[follow_up evidence context attribution].all? { |key| policy[key].is_a?(Hash) }
          raise ArgumentError, 'invalid gaia.learning settings'
        end

        %i[enabled prepare_on_idle understand_conversations wait_for_interpretation conversation_thinking
           pursue_goals ask_for_confirmation show_milestones].each do |key|
          raise ArgumentError, "gaia.learning.#{key} must be boolean" unless [true, false].include?(policy[key])
        end
        limits!(policy, conversation_thinking_budget: 1..) unless policy[:conversation_thinking_budget].nil?

        fraction!(policy, :turn_salience)
        fraction!(policy, :route_salience)
        limits!(policy[:follow_up], max_threads: 1..MIND_RECORD_LIMIT, max_episodes: 1..MIND_RECORD_LIMIT)
        validate_attribution!(policy: policy[:attribution])
        limits!(policy[:context], max_projects: 1..MIND_PROJECT_LIMIT, max_grants: 1..16, max_prior_goals: 0..4,
                                  max_recalled: 1..6, max_directives: 1..7, observation_characters: 1..2048,
                                  pending_measurements: 1..MIND_RECORD_LIMIT,
                                  pending_removals: 1..MIND_RECORD_LIMIT, departure_domain_limit: 1..)
        evidence = policy[:evidence]
        limits!(evidence, max_choices: 1..MIND_RECORD_LIMIT, max_outcomes: 1..MIND_RECORD_LIMIT,
                          min_attempts: 1..MIND_RECORD_LIMIT)
        fraction!(evidence, :min_competence)
      end
      private_class_method :validate_learning!

      def validate_partner!(policy:, **)
        limits!(policy, min_observations: 1..)
        limits!(policy, identity_decay_interval_seconds: 1..) unless policy[:identity_decay_interval_seconds].nil?
        %i[prior_strength r_amount partner_threshold identity_decay_rate].each { |field| fraction!(policy, field) }
        %i[direct_address_weight corroboration_weight].each do |field|
          value = policy[field]
          next if value.is_a?(Numeric) && value.real? && value.finite? && !value.negative?

          raise ArgumentError, "invalid gaia.partner.#{field}"
        end
      end

      def validate_attribution!(policy:, **)
        limits!(policy, max_proposals: 1.., max_recent_receipts: 1.., max_corrections: 1..,
                        max_correction_bytes: 1..CORRECTION_BYTES_LIMIT, max_artifact_spans: 0..ARTIFACT_SPAN_LIMIT)
        nil
      end

      def validate_channels!(policy:, **)
        raise ArgumentError, 'gaia.channels must be a hash' unless policy.is_a?(Hash)

        validate_cli!(policy: policy[:cli])
        validate_teams!(policy: policy[:teams])
      end
      private_class_method :validate_channels!

      def validate_cli!(policy:, **)
        raise ArgumentError, 'gaia.channels.cli must be a hash' unless policy.is_a?(Hash)

        timeout, interval = %i[review_wait_timeout review_poll_interval].map do |key|
          value = policy[key]
          seconds = nil
          seconds = value.to_f if value.is_a?(Numeric) && value.real?
          raise ArgumentError, "invalid gaia.channels.cli.#{key}" unless seconds&.finite? && seconds.positive?

          seconds
        end
        return if interval <= timeout

        raise ArgumentError, 'gaia.channels.cli.review_poll_interval exceeds review_wait_timeout'
      end

      def validate_teams!(policy:, **)
        limits!(policy, jwks_cache_ttl: 0..3600)
        nil
      end

      def validate_tick!(policy)
        raise ArgumentError, 'gaia.tick must be a hash' unless policy.is_a?(Hash)

        limits!(policy, signal_capacity: 1..SIGNAL_CAPACITY_CEILING, history_capacity: 1.., history_limit: 1..,
                        pending_outcome_limit: 1.., workspace_candidates_per_source: 1..,
                        signal_history_capacity: 0..100)
      end
      private_class_method :validate_tick!

      def validate_knowledge!(policy)
        raise ArgumentError, 'gaia.knowledge must be a hash' unless policy.is_a?(Hash)

        limits!(policy, memory_domain_limit: 1.., min_term_length: 1.., concept_page_size: 1..100,
                        memory_retrieval_limit: 1.., memory_audit_limit: 1.., retrieval_limit: 1..,
                        promotion_agenda_limit: 0..3, promotion_reflection_length: 0..500)
        fraction!(policy, :retrieval_min_confidence)
      end
      private_class_method :validate_knowledge!

      def validate_behavior!(policy:, **)
        raise ArgumentError, 'gaia.behavior must be a hash' unless policy.is_a?(Hash)

        limits!(policy, max_evidence: 2..BEHAVIOR_EVIDENCE_LIMIT, min_confirmations: 2..BEHAVIOR_EVIDENCE_LIMIT,
                        failure_limit: 1..)
        if policy[:min_confirmations] > policy[:max_evidence]
          raise ArgumentError, 'gaia.behavior.min_confirmations exceeds max_evidence'
        end

        %i[success_threshold failure_threshold dampened_confidence].each { |key| fraction!(policy, key) }
        unless policy[:failure_threshold] < 0.5 && policy[:success_threshold] > 0.5
          raise ArgumentError, 'gaia.behavior thresholds must preserve neutral feedback'
        end
        raise ArgumentError, 'dampened_confidence must stay in observe mode' if policy[:dampened_confidence] >= 0.3

        weight = policy[:emotion_weight]
        return if weight.is_a?(Numeric) && weight.real? && weight.finite? && weight >= 0

        raise ArgumentError, 'gaia.behavior.emotion_weight must be finite and nonnegative'
      end

      def limits!(policy, **ranges)
        raise ArgumentError, 'GAIA limits require a hash' unless policy.is_a?(Hash)

        ranges.each do |key, range|
          next if policy[key].is_a?(Integer) && range.cover?(policy[key])

          raise ArgumentError, "invalid GAIA limit for #{key}"
        end
      end
      private_class_method :limits!

      def fraction!(policy, key)
        value = policy[key]
        return if value.is_a?(Numeric) && value.real? && value.finite? && value.between?(0, 1)

        raise ArgumentError, "invalid GAIA fraction for #{key}"
      end
      private_class_method :fraction!
    end
  end
end
