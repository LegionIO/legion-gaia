# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/settings'
require 'legion/gaia/settings/validation'

module Legion
  module Gaia
    extend Legion::Logging::Helper

    class InvalidAgentError < ArgumentError; end

    # Trackers can load before boot. Only a running instance can bind the
    # active identity, even when an agent ID has already been configured.
    def self.agent_id(**)
      @agent_id
    end

    module Settings
      extend Legion::Logging::Helper

      # The legacy host's buffer endpoint uses the same upper bound.
      SIGNAL_CAPACITY_CEILING = 1000
      # Each record list in the version 1 mind snapshot has the same wire limit.
      MIND_RECORD_LIMIT = 128
      # Restore historical snapshots independently of current admission or read limits.
      MIND_PROJECT_LIMIT = 32
      BEHAVIOR_EVIDENCE_LIMIT = 32
      ARTIFACT_SPAN_LIMIT = 64
      # Receipts written before admission limits were configurable used this ceiling.
      CORRECTION_BYTES_LIMIT = 2048

      module_function

      def default(**)
        {
          connected: false,
          enabled: true,
          agent_id: nil,
          learning: default_learning,
          behavior: default_behavior,
          offline_threshold: 60,
          persistence: { flush_interval: 300, follow_up_threads: 32, follow_up_episodes: 96 },
          absence: { enabled: false, min_intervals: 3, missed_checks: nil,
                     cooldown: 1800, salience: 0.75, pattern_cache_ttl: 60 },
          proactive: { max_per_day: 3, min_interval: 7200, ignore_cooldown: 86_400, max_pending: 5 },
          pipeline_observation: { max_tracked: 10_000 },
          identity: { high_entropy_threshold: 0.7 },
          partner_model: {
            max_slots: 7, max_candidates: 128,
            source_confidence: { explicit: 1.0, preference_learning: 0.75, llm_inference: 0.65, observation: 0.55 }
          },
          advisory: { max_content_length: 1024, max_tick_items: 20, max_tool_hints: 5, min_tool_confidence: 0.6,
                      max_tool_predictions: 10, max_growth_frames: 5, early_imprint_observations: 5 },
          knowledge: {
            retrieval_limit: 5, retrieval_min_confidence: 0.3,
            memory_audit_limit: 20, memory_retrieval_limit: 10,
            memory_domain_limit: 5, min_term_length: 4, concept_page_size: 20,
            promotion_agenda_limit: 3, promotion_reflection_length: 500
          },
          tick: {
            enabled_optional_phases: [], signal_capacity: SIGNAL_CAPACITY_CEILING,
            history_capacity: 200, history_limit: 50, pending_outcome_limit: 200,
            workspace_candidates_per_source: 10, signal_history_capacity: 100
          },
          shutdown: { heartbeat_wait_timeout: 30.0, heartbeat_wait_log_interval: 5.0 },
          channels: default_channels,
          router: { mode: false, worker_id: nil, allowed_worker_ids: [] },
          session: { persistence: 'auto', ttl: 86_400 },
          output: { mobile_max_length: 500, teams_desktop_max_length: 4000, slack_max_length: 3000,
                    voice_max_length: 200, suggest_channel_switch: true },
          notifications: default_notifications,
          partner: default_partner,
          gut: default_gut,
          anticipation: default_anticipation
        }
      end

      def default_learning(**)
        {
          enabled: true, prepare_on_idle: true, understand_conversations: true,
          wait_for_interpretation: false, conversation_thinking: false, conversation_thinking_budget: nil,
          conversation: nil,
          pursue_goals: true, ask_for_confirmation: true, show_milestones: true,
          turn_salience: 0.9, route_salience: 0.8,
          follow_up: { max_threads: 32, max_episodes: 96 },
          attribution: { max_proposals: 128, max_recent_receipts: 128, max_corrections: 128,
                         max_correction_bytes: CORRECTION_BYTES_LIMIT, max_artifact_spans: ARTIFACT_SPAN_LIMIT },
          evidence: { max_choices: 128, max_outcomes: 128, min_attempts: 2, min_competence: 0.5 },
          context: {
            max_projects: MIND_PROJECT_LIMIT, max_grants: 16, max_prior_goals: 4, max_recalled: 6,
            max_directives: 7, observation_characters: 2048, pending_measurements: MIND_RECORD_LIMIT,
            pending_removals: 64, departure_domain_limit: 8192
          }
        }
      end

      def default_behavior(**)
        {
          max_evidence: BEHAVIOR_EVIDENCE_LIMIT, min_confirmations: 2, failure_limit: 3, dampened_confidence: 0.29,
          emotion_weight: 3.0, success_threshold: 0.6, failure_threshold: 0.4
        }
      end

      def default_partner(**)
        {
          prior_strength: 0.5,
          r_amount: 0.1,
          direct_address_weight: 1.5,
          corroboration_weight: 1.3,
          partner_threshold: 0.6,
          min_observations: 2,
          identity_decay_interval_seconds: nil,
          identity_decay_rate: 0.002
        }
      end

      def default_channels(**)
        {
          cli: { enabled: true, review_wait_timeout: 300.0, review_poll_interval: 1.0 },
          teams: { enabled: false, app_id: nil, default_conversation_id: nil, jwks_cache_ttl: 3600 },
          slack: { enabled: false, signing_secret: nil, bot_token: nil, default_webhook: nil }
        }
      end

      def default_gut(**)
        {
          latency_budget_ms: 50.0,
          correction_min_strength: 0.6,
          correction_trace_limit: 20, synapse_limit: 128
        }
      end

      def default_anticipation(**)
        {
          actionable_threshold: 0.65, max_predictions: 100, prestage_ratio: 0.25, max_prestaged: 20
        }
      end

      def default_notifications(**)
        {
          enabled: true,
          quiet_hours: { enabled: false, schedule: [] },
          priority_override: :urgent,
          priority_values: { critical: 1.0, urgent: 0.8, normal: 0.5, low: 0.2, ambient: 0.0 },
          behavioral_thresholds: { critical: 0.0, urgent: 0.0, normal: 0.3, low: 0.5, ambient: 0.7 },
          threshold_modifier: 0.3,
          idle_window: 3600,
          presence_ttl: 120,
          max_pending_per_owner: 5,
          delay_queue_max: 100,
          max_delay: 14_400
        }
      end
    end
  end
end

Legion::Settings.register_library(:gaia, Legion::Gaia::Settings.default)
