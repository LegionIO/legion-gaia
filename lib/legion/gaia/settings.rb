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

      module_function

      def default(**)
        {
          connected: false,
          enabled: true,
          agent_id: nil,
          learning: {
            enabled: true, prepare_on_idle: true, understand_conversations: true,
            pursue_goals: true, ask_for_confirmation: false
          },
          heartbeat_interval: 1,
          offline_threshold: 60,
          pipeline_observation: { max_tracked: 10_000 },
          identity: { high_entropy_threshold: 0.7 },
          partner_model: { max_slots: 7 },
          knowledge: {
            retrieval_limit: 5, retrieval_min_confidence: 0.3,
            memory_audit_limit: 20, memory_retrieval_limit: 10
          },
          tick: { enabled_optional_phases: [] },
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
