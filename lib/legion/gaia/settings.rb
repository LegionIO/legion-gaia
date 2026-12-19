# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/settings'
require 'legion/settings/deep_merge'

module Legion
  module Gaia
    extend Legion::Logging::Helper

    class InvalidAgentError < ArgumentError; end

    # Trackers can load before boot. Only a running instance can bind the
    # active identity, even when an agent ID has already been configured.
    def self.agent_id(**)
      @agent_id
    end

    def self.settings(**)
      Legion::Gaia::Settings.effective(configured: Legion::Settings[:gaia], connected: @started == true)
    end

    module Settings
      extend Legion::Logging::Helper

      # The legacy host's buffer endpoint uses the same upper bound.
      SIGNAL_CAPACITY_CEILING = 1000
      # Each record list in the version 1 mind snapshot has the same wire limit.
      MIND_RECORD_LIMIT = 128

      module_function

      def default(**)
        {
          connected: false,
          enabled: true,
          agent_id: nil,
          learning: default_learning,
          behavior: default_behavior,
          heartbeat_interval: 1,
          offline_threshold: 60,
          pipeline_observation: { max_tracked: 10_000 },
          identity: { high_entropy_threshold: 0.7 },
          partner_model: { max_slots: 7 },
          knowledge: {
            retrieval_limit: 5, retrieval_min_confidence: 0.3,
            memory_audit_limit: 20, memory_retrieval_limit: 10,
            memory_domain_limit: 5, min_term_length: 4, concept_page_size: 20
          },
          tick: {
            enabled_optional_phases: [], signal_capacity: SIGNAL_CAPACITY_CEILING,
            history_capacity: 200, history_limit: 50, pending_outcome_limit: 200,
            workspace_candidates_per_source: 10
          },
          shutdown: { heartbeat_wait_timeout: 30.0, heartbeat_wait_log_interval: 5.0 },
          channels: default_channels,
          router: { mode: false, worker_id: nil, allowed_worker_ids: [] },
          session: { persistence: 'auto', ttl: 86_400 },
          output: { mobile_max_length: 500, suggest_channel_switch: true },
          notifications: default_notifications,
          partner: default_partner,
          gut: default_gut,
          anticipation: default_anticipation
        }
      end

      # Keep standalone boots and host defaults identical. Reject invalid
      # wait intervals here so a bad configuration cannot block shutdown.
      def effective(configured:, connected:, **)
        defaults = default
        return defaults.merge(connected: connected) unless configured.is_a?(Hash)

        values = Legion::Settings::DeepMerge.merge_defaults(defaults: defaults, settings: configured)
        validate_policies!(values, configured)
        values[:connected] = connected
        cadence = Float(values[:heartbeat_interval], exception: false)
        values[:heartbeat_interval] = cadence&.finite? && cadence.positive? ? cadence : defaults[:heartbeat_interval]
        shutdown = values[:shutdown].is_a?(Hash) ? values[:shutdown] : {}
        values[:shutdown] = defaults[:shutdown].to_h do |key, fallback|
          candidate = Float(shutdown[key], exception: false)
          [key, candidate&.finite? && candidate.positive? ? candidate : fallback]
        end
        limit = values[:pipeline_observation]
        unless limit.is_a?(Hash) && limit[:max_tracked].is_a?(Integer) && limit[:max_tracked].positive?
          values[:pipeline_observation] = defaults[:pipeline_observation]
        end
        values
      end

      def validate_policies!(values, configured)
        validate_learning!(values[:learning]) if configured.key?(:learning)
        validate_behavior!(values[:behavior]) if configured.key?(:behavior)
        validate_tick!(values[:tick]) if configured.key?(:tick)
        validate_knowledge!(values[:knowledge]) if configured.key?(:knowledge)
      end
      private_class_method :validate_policies!

      def default_learning(**)
        {
          enabled: true, prepare_on_idle: true, understand_conversations: true,
          pursue_goals: true, ask_for_confirmation: false, turn_salience: 0.9, route_salience: 0.8,
          follow_up: default_follow_up,
          attribution: { max_proposals: 128, max_recent_receipts: 128, max_corrections: 128 },
          evidence: { max_choices: 128, max_outcomes: 128, min_attempts: 2, min_competence: 0.5 },
          context: {
            max_projects: 32, max_grants: 16, max_prior_goals: 4, max_recalled: 6,
            max_directives: 7, observation_characters: 2048
          }
        }
      end

      def default_follow_up(**)
        { max_threads: 32, max_episodes: 96 }
      end

      def default_behavior(**)
        {
          max_evidence: 32, min_confirmations: 2, failure_limit: 3, dampened_confidence: 0.29,
          emotion_weight: 3.0, success_threshold: 0.6, failure_threshold: 0.4
        }
      end

      # Snapshot formats keep their hard bounds. Operators can narrow how much
      # evidence a decision uses without rewriting an existing relationship.
      def validate_learning!(policy)
        unless policy.is_a?(Hash) && %i[follow_up evidence context attribution].all? { |key| policy[key].is_a?(Hash) }
          raise ArgumentError, 'invalid gaia.learning settings'
        end

        %i[enabled prepare_on_idle understand_conversations pursue_goals ask_for_confirmation].each do |key|
          raise ArgumentError, "gaia.learning.#{key} must be boolean" unless [true, false].include?(policy[key])
        end
        fraction!(policy, :turn_salience)
        fraction!(policy, :route_salience)
        limits!(policy[:follow_up], max_threads: 1..MIND_RECORD_LIMIT, max_episodes: 1..MIND_RECORD_LIMIT)
        limits!(policy[:attribution], max_proposals: 1.., max_recent_receipts: 1.., max_corrections: 1..)
        limits!(policy[:context], max_projects: 1..32, max_grants: 1..16, max_prior_goals: 0..4,
                                  max_recalled: 1..6, max_directives: 1..7, observation_characters: 1..2048)
        evidence = policy[:evidence]
        limits!(evidence, max_choices: 1..MIND_RECORD_LIMIT, max_outcomes: 1..MIND_RECORD_LIMIT,
                          min_attempts: 1..MIND_RECORD_LIMIT)
        fraction!(evidence, :min_competence)
      end
      private_class_method :validate_learning!

      def validate_tick!(policy)
        raise ArgumentError, 'gaia.tick must be a hash' unless policy.is_a?(Hash)

        limits!(policy, signal_capacity: 1..SIGNAL_CAPACITY_CEILING, history_capacity: 1.., history_limit: 1..,
                        pending_outcome_limit: 1.., workspace_candidates_per_source: 1..)
      end
      private_class_method :validate_tick!

      def validate_knowledge!(policy)
        raise ArgumentError, 'gaia.knowledge must be a hash' unless policy.is_a?(Hash)

        limits!(policy, memory_domain_limit: 1.., min_term_length: 1.., concept_page_size: 1..100)
      end
      private_class_method :validate_knowledge!

      def validate_behavior!(policy)
        raise ArgumentError, 'gaia.behavior must be a hash' unless policy.is_a?(Hash)

        limits!(policy, max_evidence: 2..32, min_confirmations: 2..32, failure_limit: 1..)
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
      private_class_method :validate_behavior!

      def limits!(policy, **ranges)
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

      def default_partner(**)
        {
          prior_strength: 0.5,
          r_amount: 0.1,
          direct_address_weight: 1.5,
          corroboration_weight: 1.3,
          partner_threshold: 0.6,
          identity_decay_rate: 0.002
        }
      end

      def default_channels(**)
        {
          cli: { enabled: true },
          teams: { enabled: false, app_id: nil, default_conversation_id: nil },
          slack: { enabled: false, signing_secret: nil, bot_token: nil, default_webhook: nil }
        }
      end

      def default_gut(**)
        {
          latency_budget_ms: 50.0,
          correction_min_strength: 0.6,
          correction_trace_limit: 20
        }
      end

      def default_anticipation(**)
        {
          actionable_threshold: 0.65
        }
      end

      def default_notifications(**)
        {
          enabled: true,
          quiet_hours: { enabled: false, schedule: [] },
          priority_override: :urgent,
          delay_queue_max: 100,
          max_delay: 14_400
        }
      end
    end
  end
end
