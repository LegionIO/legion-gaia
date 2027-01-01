# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/behavioral_synapse'
require 'legion/gaia/correction'
require 'legion/gaia/partner_model'
require 'legion/gaia/phase_wiring'
require 'legion/gaia/tracker_persistence'

module Legion
  module Gaia
    # H5 — fast per-response conflict detection (v1: correction veto only).
    #
    # Runs at the final-delivery hook (response_return). Deterministic pattern matching
    # against high-strength correction traces and transform-tier behavioral synapses.
    # No LLM calls. Must complete within the latency budget (default 50ms).
    #
    # The gut itself is a behavioral synapse (domain: 'gut') whose autonomy_mode gates
    # what happens: observe = audit-only, filter = restraint directives, transform+ = veto.
    # New partners always start in observe mode (emergent confidence 0.3 → observe tier).
    module Gut
      class << self
        include Legion::Logging::Helper
      end

      module_function

      # Check for conflicts between draft response stats and known corrections/synapses.
      #
      # @param identity [String] partner identity
      # @param draft_stats [Hash] stats about the draft response, e.g.
      #   { length_tokens:, format:, domain:, content_flags: [] }
      # @return [Hash, nil]
      #   { conflict: true, confidence: Float, violated_trace_ids: [...], directive: Hash }
      #   { conflict: false }
      #   nil when gut check unavailable (no memory, no synapses, or latency exceeded)
      def check(identity:, draft_stats:, **)
        require 'legion/gaia'
        return unless Legion::Gaia.advisory_access?(identity: identity)

        deadline = monotonic_now + (Legion::Settings[:gaia][:gut][:latency_budget_ms] / 1000.0)

        gut_synapse = Legion::Gaia::BehavioralSynapse.for(identity: identity.to_s, domain: 'gut')
        gut_mode = gut_mode_for(gut_synapse: gut_synapse)

        return nil if gut_mode == :unavailable

        all_violations = collect_violations(identity: identity.to_s, draft_stats: draft_stats, deadline: deadline)
        unless all_violations
          log.debug('[gut] action=check result=unavailable')
          return nil
        end
        return unless Legion::Gaia.advisory_access?(identity: identity)
        return { conflict: false } if all_violations.empty?

        violated_trace_ids = all_violations.flat_map { |v| v[:trace_ids] }.uniq
        confidence         = all_violations.map { |v| v[:strength] }.max.to_f
        directive          = all_violations.first[:directive] || {}

        log.info("[gut] action=check violations=#{all_violations.size} mode=#{gut_mode}")

        { conflict: true, confidence: confidence, violated_trace_ids: violated_trace_ids, directive: directive }
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.gut.check')
        nil
      end

      def collect_violations(identity:, draft_stats:, deadline:, **)
        corrections = correction_traces_for(identity: identity, draft_stats: draft_stats, deadline: deadline)
        return unless corrections

        violations = check_correction_traces(identity: identity, draft_stats: draft_stats,
                                             deadline: deadline, traces: corrections)
        return unless violations

        corrected_domains = corrections.filter_map { |trace| corrected_domain(trace: trace) }
        synapse_violations = check_transform_synapses(identity: identity, draft_stats: draft_stats,
                                                      deadline: deadline, excluded_domains: corrected_domains)
        violations + synapse_violations if synapse_violations
      end

      def monotonic_now(**)
        ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
      end

      def deadline_exceeded?(deadline:, **)
        monotonic_now >= deadline
      end

      # Returns the autonomy mode for the gut synapse, or :unavailable if gut should not run.
      # New partners get :observe (observe = audit only, no veto action).
      def gut_mode_for(gut_synapse:, **)
        return :observe if gut_synapse.nil?

        Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: gut_synapse[:confidence].to_f)
      end

      # Compare draft_stats against high-strength correction traces for the partner.
      # Returns array of violation hashes, or nil if deadline exceeded.
      def check_correction_traces(identity:, draft_stats:, deadline:, traces: nil, **)
        correction_traces = traces || correction_traces_for(identity: identity, draft_stats: draft_stats,
                                                            deadline: deadline)
        return nil unless correction_traces

        correction_traces.filter_map do |trace|
          return nil if deadline_exceeded?(deadline: deadline)

          next unless trace_conflicts_with_draft?(trace: trace, draft_stats: draft_stats)

          { trace_ids: [trace[:trace_id].to_s], strength: trace[:strength].to_f,
            directive: directive_from_trace(trace: trace) }
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.gut.check_correction_traces')
        []
      end

      def correction_traces_for(identity:, draft_stats:, deadline:, **)
        return nil if deadline_exceeded?(deadline: deadline)

        settings = Legion::Settings[:gaia][:gut]
        limit = settings[:correction_trace_limit].to_i.clamp(0, 100)
        traces = memory_correction_traces(identity: identity, min_strength: settings[:correction_min_strength],
                                          limit: limit)
        return nil if deadline_exceeded?(deadline: deadline)

        scoped = Legion::Gaia::PartnerModel.scoped_traces(
          identity: identity, conversation_id: draft_stats[:conversation_id], context_key: draft_stats[:context_key],
          task: draft_stats[:domain], traces: traces
        )
        rejected = scoped.flat_map do |trace|
          payload = trace[:content_payload]
          payload.is_a?(Hash) ? Array(payload[:applied_trace_ids]) : []
        end.map(&:to_s)
        corrected_domains = {}
        scoped.first(limit).select do |trace|
          next false unless correction_trace?(trace: trace)
          next false unless trace[:strength].to_f >= settings[:correction_min_strength]
          next false if rejected.include?(trace[:trace_id].to_s)

          domain = corrected_domain(trace: trace)
          if domain
            next false if corrected_domains[domain]

            corrected_domains[domain] = true
          end
          true
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.gut.correction_traces_for')
        nil
      end

      def corrected_domain(trace:, **)
        payload = trace[:content_payload]
        payload[:domain].to_s if payload.is_a?(Hash) && payload[:corrected_constraint] && payload[:domain]
      end

      def memory_correction_traces(identity:, min_strength:, limit:, **)
        scope = Legion::Gaia::PhaseWiring.private_runner_scope(identity: identity)
        return [] unless scope

        runner = Legion::Gaia.registry&.runner_instances_for(identity: identity)&.dig(:Memory_Traces)
        return [] unless Legion::Gaia::PhaseWiring.scoped_runner_api?(runner: runner, methods: [:retrieve_by_domain])

        result = runner.retrieve_by_domain(domain_tag: "partner:#{identity}", identity: identity,
                                           agent_id: scope[:agent_id], min_strength: min_strength, limit: limit)
        Array(result[:traces])
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.gut.memory_correction_traces')
        []
      end

      # Check transform-tier behavioral synapses for conflicts with draft stats.
      # Returns array of violation hashes, or nil if deadline exceeded.
      def check_transform_synapses(identity:, draft_stats:, deadline:, excluded_domains: [], **)
        return nil if deadline_exceeded?(deadline: deadline)

        synapses = Legion::Gaia::BehavioralSynapse.all_for(identity: identity)
        limit = Legion::Settings[:gaia][:gut][:synapse_limit]
        transform_synapses = synapses.first(limit).select do |s|
          next false if s[:observe_only]

          next false unless s[:identity].to_s == identity && s[:status].to_s == 'active'
          next false if excluded_domains.include?(s[:domain].to_s)

          mode = Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: s[:confidence].to_f)
          %i[transform autonomous].include?(mode)
        end

        transform_synapses.filter_map do |synapse|
          return nil if deadline_exceeded?(deadline: deadline)

          next unless synapse_conflicts_with_draft?(synapse: synapse, draft_stats: draft_stats)

          { trace_ids: Array(synapse[:evidence_trace_ids]), strength: synapse[:confidence].to_f,
            directive: synapse[:directive].is_a?(Hash) ? synapse[:directive] : {} }
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.gut.check_transform_synapses')
        []
      end

      def correction_trace?(trace:, **)
        return false unless trace.is_a?(Hash)

        trace[:trace_type].to_s == 'correction' ||
          Array(trace[:domain_tags]).any? { |tag| tag.to_s == 'correction' }
      end

      # Checks if a correction trace conflicts with the draft stats.
      # Conflict = the draft exhibits a pattern that the correction explicitly negated.
      def trace_conflicts_with_draft?(trace:, draft_stats:, **)
        payload = correction_payload(trace: trace)
        return false unless payload.is_a?(Hash)

        stats = draft_stats.is_a?(Hash) ? draft_stats : {}
        trace_verbosity_conflict?(payload: payload, stats: stats) ||
          trace_format_conflict?(payload: payload, stats: stats) ||
          trace_content_flag_conflict?(payload: payload, stats: stats) ||
          trace_source_conflict?(payload: payload, stats: stats)
      end

      def trace_verbosity_conflict?(payload:, stats:, **)
        budget = payload[:budget_tokens] || payload[:max_tokens]
        budget && stats[:length_tokens].to_i > budget.to_i
      end

      def trace_format_conflict?(payload:, stats:, **)
        return stats[:format].to_s != payload[:format].to_s if payload[:format] && stats[:format]
        return false unless payload[:rejected_format]

        stats[:format].to_s == payload[:rejected_format].to_s
      end

      def trace_content_flag_conflict?(payload:, stats:, **)
        return false unless payload[:rejected_content_flags].is_a?(Array)

        draft_flags = Array(stats[:content_flags]).map(&:to_s)
        rejected    = payload[:rejected_content_flags].map(&:to_s)
        draft_flags.intersect?(rejected)
      end

      def trace_source_conflict?(payload:, stats:, **)
        return false unless payload[:correction_type].to_s == 'explicit_negative_feedback'

        applied_ids = Array(stats[:behavioral_synapse_ids]) + Array(stats.dig(:applied_signals,
                                                                              :behavioral_synapse_ids))
        return true if applied_ids.map(&:to_s).intersect?(Array(payload[:applied_synapse_ids]).map(&:to_s))

        applied_trace_ids = Array(stats[:trace_ids]) + Array(stats.dig(:applied_signals, :trace_ids))
        applied_trace_ids.map(&:to_s).intersect?(Array(payload[:applied_trace_ids]).map(&:to_s))
      end

      # Checks if a transform-tier synapse's directive conflicts with draft stats.
      def synapse_conflicts_with_draft?(synapse:, draft_stats:, **)
        directive = synapse[:directive]
        return false unless directive.is_a?(Hash)

        stats = draft_stats.is_a?(Hash) ? draft_stats : {}
        synapse_budget_conflict?(directive: directive, stats: stats) ||
          synapse_format_conflict?(directive: directive, stats: stats)
      end

      def synapse_budget_conflict?(directive:, stats:, **)
        return false unless directive[:budget_ratio]

        baseline  = stats[:baseline_tokens].to_i
        draft_len = stats[:length_tokens].to_i
        allowed   = (baseline * directive[:budget_ratio].to_f).to_i
        allowed.positive? && draft_len > allowed
      end

      def synapse_format_conflict?(directive:, stats:, **)
        return false unless directive[:format] && stats[:format]

        stats[:format].to_s != directive[:format].to_s
      end

      def directive_from_trace(trace:, **)
        payload = correction_payload(trace: trace)
        return {} unless payload.is_a?(Hash)

        payload.slice(:budget_tokens, :max_tokens, :format, :rejected_format, :rejected_content_flags, :correction_type)
      end

      def correction_payload(trace:, **)
        payload = trace[:content_payload]
        return unless payload.is_a?(Hash)

        fields = payload.slice(:applied_synapse_ids, :applied_trace_ids)
        if %w[explicit_negative_feedback explicit_correction].include?(payload[:correction_type].to_s)
          fields[:correction_type] = payload[:correction_type]
        end
        limits = Legion::Gaia::Correction.constraint(value: payload.fetch(:corrected_constraint, payload), stored: true)
        limits.is_a?(Hash) ? fields.merge(limits) : fields
      end
    end
  end
end
