# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/extensions/agentic/social/calibration/helpers/constants'
require 'legion/extensions/mesh/helpers/preference_profile'
require 'legion/gaia/behavioral_synapse'
require 'legion/gaia/correction'
require 'legion/gaia/response_attribution'
require 'legion/gaia/tracker_persistence'

module Legion
  module Gaia
    module PartnerModel
      class << self
        include Legion::Logging::Helper
      end

      # Working-memory slot competition (§12.4).
      # Only filter/transform/autonomous tier synapses compete — observe-tier synapses are
      # tracked separately via observe_mode_entries and never consume working-memory slots.
      MAX_WORKING_MEMORY_SLOTS = 7

      DOMAIN_ADVISORY_TYPES = {
        'tone' => :tone_adjustment,
        'formality' => :tone_adjustment,
        'brevity' => :verbosity_adjustment,
        'verbosity' => :verbosity_adjustment,
        'detail' => :verbosity_adjustment,
        'length' => :verbosity_adjustment,
        'format' => :format_adjustment,
        'code' => :format_adjustment
      }.freeze
      INFERRED_SOURCES = %i[inferred preference_learning llm_inference observation].freeze

      module_function

      # Build the working-memory slot array for this identity.
      #
      # @param identity [String, Symbol] the partner identity key
      # @param synapses [Array, nil] BehavioralSynapse entries; fetched from store if nil
      # @param traces   [Array, nil] episodic/semantic trace hashes from lex-agentic-memory
      # @param preferences [Array, nil] PreferenceProfile directives with :source and :content
      # @yield [Array<Hash>] Selected episodic notes when the caller renders them on the current turn.
      # @return [Array<Hash>] at most MAX_WORKING_MEMORY_SLOTS slot hashes, sorted by score desc
      def build(identity:, synapses: nil, traces: nil, preferences: nil, conversation_id: nil, context_key: nil,
                task: nil, **)
        identity_str = identity.to_s
        return [] if identity_str.empty?
        return [] if Legion::Gaia::BondRegistry.blocked?(identity: identity_str)

        preferences ||= preferences_for(identity: identity_str)
        traces = scoped_traces(identity: identity_str, conversation_id: conversation_id, traces: traces,
                               context_key: context_key, task: task)
        rejected_ids = rejected_source_ids(traces: traces)

        candidates = synapse_candidates(identity: identity_str, synapses: synapses)
        # Every authorized correction can veto a rejected source. The candidate
        # budget limits ranking only after that veto list has been collected.
        limit = Legion::Settings[:gaia][:partner_model][:max_candidates]
        candidates.concat(trace_candidates(traces: traces.first(limit)))
        candidates.concat(preference_candidates(preferences: preferences, identity: identity_str))
        candidates.reject! { |candidate| rejected_ids.include?([candidate[:type], candidate[:source_id].to_s]) }
        candidates.each { |candidate| candidate[:advisory_type] = advisory_type_for(candidate: candidate) }
        apply_calibration_weights!(candidates: candidates, identity: identity_str)
        selected = select_slots(candidates: candidates)
        return selected unless block_given? && selected.any? { |row| row[:source] == :memory }

        yield selected.select { |row| row[:source] == :memory }
        select_slots(candidates: candidates.reject { |row| row[:source] == :memory })
      end

      def rejected_source_ids(traces:, **)
        traces.flat_map do |trace|
          payload = trace[:content_payload]
          next [] unless Array(trace[:domain_tags]).include?('correction') && payload.is_a?(Hash)

          Array(payload[:applied_synapse_ids]).map { |id| [:synapse, id.to_s] } +
            Array(payload[:applied_trace_ids]).map { |id| [:trace, id.to_s] }
        end.to_set
      end

      def select_slots(candidates:, **)
        strongest = candidates.group_by { |candidate| candidate[:domain] }.values.flat_map do |entries|
          precedence = entries.map { |entry| source_precedence(candidate: entry) }.max
          eligible = entries.select { |entry| source_precedence(candidate: entry) == precedence }
          # An episode is supporting evidence. It may coexist with a habit,
          # but duplicates must never crowd out the other working-memory slots.
          memories, rules = eligible.partition { |entry| entry[:source] == :memory }
          [rules.max_by { |entry| slot_score(candidate: entry) }, *memories.uniq { |item| item[:content] }].compact
        end
        limit = Legion::Settings[:gaia][:partner_model][:max_slots]
        strongest.sort_by { |candidate| [-source_precedence(candidate: candidate), -slot_score(candidate: candidate)] }
                 .first(limit.to_i.clamp(0, MAX_WORKING_MEMORY_SLOTS))
                 .map do |candidate|
          candidate.slice(:type, :domain, :content, :strength, :source_id, :autonomy_mode, :source, :advisory_type)
        end
      end

      def scoped_traces(identity:, conversation_id:, traces:, context_key: nil, task: nil, **)
        corrections = Legion::Gaia::ResponseAttribution.corrections_for(identity: identity,
                                                                        context_key: context_key,
                                                                        conversation_id: conversation_id)
        entries = corrections + Array(traces).first(Legion::Settings[:gaia][:partner_model][:max_candidates])
        scoped = entries.filter_map do |entry|
          next unless entry.is_a?(Hash)

          trace = entry.fetch(:trace, entry)
          next unless trace.is_a?(Hash) && Array(trace[:domain_tags]).include?("partner:#{identity}")

          payload = Legion::Gaia::Correction.screened(payload: trace[:content_payload], stored: true)
          next if payload.is_a?(Hash) && payload.fetch(:context_key, 'global') != (context_key || 'global')
          next unless Legion::Gaia::Correction.applies_to_task?(trace: trace, payload: payload, task: task)

          scope = payload[:conversation_id] if payload.is_a?(Hash)
          next if scope && scope.to_s != conversation_id.to_s

          trace.merge(content_payload: payload)
        end
        scoped.uniq do |trace|
          payload = trace[:content_payload]
          (payload[:feedback_id] if payload.is_a?(Hash)) || trace[:trace_id]
        end
      end

      def preferences_for(identity:, **)
        active = Legion::Gaia.mind
        return active.preferences(identity: identity) if active

        runner = Legion::Gaia.registry&.runner_instances_for(identity: identity)&.dig(:Memory_Traces)
        return [] unless runner && Legion::Gaia.agent_id

        Legion::Extensions::Mesh::Helpers::PreferenceProfile.effective_preferences(
          owner_id: identity, agent_id: Legion::Gaia.agent_id, runner: runner
        )
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.partner_model.preferences_for')
        nil
      end

      def source_precedence(candidate:, **)
        return 3 if candidate[:source] == :correction
        return 2 if candidate[:source] == :explicit && candidate[:type] == :preference
        return 1 if candidate[:source] == :explicit

        0
      end

      def advisory_type_for(candidate:, **)
        return candidate[:advisory_type].to_sym unless candidate[:advisory_type].to_s.empty?

        DOMAIN_ADVISORY_TYPES.fetch(candidate[:domain].to_s) do
          candidate[:source] == :memory ? :context_injection : :partner_hint
        end
      end

      def apply_calibration_weights!(candidates:, identity:, **)
        runner = Legion::Gaia.calibration_runner_for(identity: identity, create: false)
        return unless runner

        result = runner.calibration_weights(identity: identity, agent_id: Legion::Gaia.agent_id)
        return unless result.is_a?(Hash) && result[:success] == true && result[:weights].is_a?(Hash)

        neutral = Legion::Extensions::Agentic::Social::Calibration::Helpers::Constants::NEUTRAL_SCORE
        weights = result[:weights]
        candidates.reject! do |candidate|
          next false unless INFERRED_SOURCES.include?(candidate[:source])

          type = candidate[:advisory_type]
          weight = weights.key?(type) ? weights[type] : weights[type.to_s]
          next false unless weight.is_a?(Numeric) && weight.finite?

          weight = weight.clamp(0.0, 1.0)
          candidate[:selection_weight] = weight / neutral
          Legion::Extensions::Agentic::Social::Calibration::Helpers::Constants.suppress?(score: weight)
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.partner_model.apply_calibration_weights')
      end

      # Returns observe-tier synapses for this identity (transparency surface — not in working memory).
      #
      # @param identity [String, Symbol]
      # @return [Array<Hash>]
      def observe_mode_entries(identity:, **)
        identity_str = identity.to_s
        all = Legion::Gaia::BehavioralSynapse.all_for(identity: identity_str)
        all.select { |entry| entry[:observe_only] || autonomy_tier(confidence: entry[:confidence]) == :observe }
           .map do |entry|
             { type: :synapse, domain: entry[:domain], content: entry[:directive],
               strength: entry[:confidence], source_id: entry[:id], autonomy_mode: :observe }
           end
      end

      # --- private helpers ---

      def synapse_candidates(identity:, synapses:, **)
        entries = synapses || Legion::Gaia::BehavioralSynapse.all_for(identity: identity)
        limit = Legion::Settings[:gaia][:partner_model][:max_candidates]
        entries.first(limit).filter_map do |entry|
          next unless entry[:identity].to_s == identity
          next unless entry[:status].to_s == 'active' && !entry[:observe_only]

          tier = autonomy_tier(confidence: entry[:confidence])
          next unless %i[filter transform autonomous].include?(tier)

          { type: :synapse, domain: entry[:domain], content: entry[:directive],
            strength: entry[:confidence].to_f, emotional_intensity: entry[:emotional_intensity].to_f,
            source: entry[:origin].to_s == 'explicit' ? :explicit : :inferred,
            source_id: entry[:id], autonomy_mode: tier, advisory_type: entry[:advisory_type] }
        end
      end

      # Traces have already passed the single ownership and conversation boundary in scoped_traces.
      def trace_candidates(traces:, **)
        corrected_domains = {}
        traces.filter_map do |trace|
          candidate = trace_candidate(trace: trace)
          next unless candidate

          domain = candidate[:domain]
          if candidate[:source] == :correction && !domain.empty?
            next if corrected_domains[domain]

            corrected_domains[domain] = true
          end
          candidate
        end
      end

      def trace_candidate(trace:, **)
        tags = Array(trace[:domain_tags])
        payload = trace[:content_payload]
        correction = tags.include?('correction') || trace[:trace_type].to_s == 'correction'
        content = Legion::Gaia::Correction.trace_content(payload: payload, correction: correction)
        return if [nil, '', {}, []].include?(content)

        domain = payload[:domain] if payload.is_a?(Hash)
        domain ||= tags.find { |tag| tag != 'correction' && !tag.start_with?('partner:') }
        domain = Legion::Gaia::Correction.label(value: domain) if correction
        { type: :trace, domain: domain.to_s, content: content,
          strength: (trace[:strength] || trace[:confidence]).to_f,
          emotional_intensity: (trace[:emotional_intensity] || 0.5).to_f,
          source_id: trace[:trace_id], autonomy_mode: nil,
          source: correction ? :correction : :memory, advisory_type: trace[:advisory_type] }
      end

      def preference_candidates(preferences:, identity:, **)
        return [] unless preferences.is_a?(Array)

        options = Legion::Settings[:gaia][:partner_model]
        confidence = options[:source_confidence]
        preferences.first(options[:max_candidates]).filter_map do |pref|
          next unless (pref[:identity] || pref[:owner_id]).to_s == identity
          next if pref[:revoked] || pref[:status].to_s == 'revoked'

          source_key = pref[:source].to_s.to_sym
          {
            type: :preference, domain: pref[:domain].to_s,
            content: pref[:content] || pref[:directive],
            strength: confidence.fetch(source_key, confidence[:observation]),
            emotional_intensity: 0.3, source_id: pref[:id], autonomy_mode: nil,
            source: source_key, advisory_type: pref[:advisory_type]
          }
        end
      end

      def slot_score(candidate:, **)
        strength  = candidate[:strength].to_f
        intensity = candidate[:emotional_intensity].to_f
        strength * (1.0 + intensity) * candidate.fetch(:selection_weight, 1.0)
      end

      def autonomy_tier(confidence:, **)
        Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: confidence.to_f)
      end
    end
  end
end
