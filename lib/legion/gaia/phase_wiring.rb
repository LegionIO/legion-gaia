# frozen_string_literal: true

require 'digest/sha2'
require 'securerandom'
require 'legion/apollo/helpers/gaia_state'
require 'legion/extensions/agentic/self/tick_metrics'
require 'legion/extensions/agentic/language/helpers/dream'
require 'legion/gaia/bond_registry'
require 'legion/gaia/mind/store'
require 'legion/gaia/runner_host'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/tracker_persistence'

module Legion
  module Gaia
    module PhaseWiring # rubocop:disable Metrics/ModuleLength
      class << self
        include Legion::Logging::Helper
      end

      PHASE_MAP = {
        sensory_processing: { ext: :Attention, runner: :Attention, fn: :filter_signals }.freeze,
        emotional_evaluation: { ext: :Emotion, runner: :Valence, fn: :evaluate_valence }.freeze,
        memory_retrieval: { ext: :Memory, runner: :Traces, fn: :retrieve_ranked }.freeze,
        knowledge_retrieval: { ext: :Apollo, runner: :Request, fn: :retrieve }.freeze,
        # The live GAIA mind owns this phase. A second runner would have an empty fingerprint.
        identity_entropy_check: [].freeze,
        working_memory_integration: { ext: :Curiosity, runner: :Curiosity, fn: :detect_gaps }.freeze,
        procedural_check: { ext: :Coldstart, runner: :Coldstart, fn: :coldstart_progress }.freeze,
        prediction_engine: { ext: :Prediction, runner: :Prediction, fn: :predict }.freeze,
        mesh_interface: { ext: :Mesh, runner: :Mesh, fn: :mesh_status }.freeze,
        social_cognition: { ext: :Social, runner: :Social, fn: :update_social }.freeze,
        theory_of_mind: { ext: :Social, runner: :TheoryOfMind, fn: :update_theory_of_mind }.freeze,
        gut_instinct: { ext: :Emotion, runner: :Gut, fn: :gut_instinct }.freeze,
        action_selection: { ext: :Volition, runner: :Volition, fn: :form_intentions }.freeze,
        memory_consolidation: { ext: :Memory, runner: :Consolidation, fn: :decay_cycle }.freeze,
        homeostasis_regulation: { ext: :Homeostasis, runner: :Homeostasis, fn: :regulate }.freeze,
        post_tick_reflection: { ext: :Reflection, runner: :Reflection, fn: :reflect }.freeze,

        # Dream cycle phases
        memory_audit: { ext: :Memory, runner: :Traces, fn: :retrieve_ranked }.freeze,
        association_walk: { ext: :Memory, runner: :Consolidation, fn: :hebbian_link }.freeze,
        contradiction_resolution: { ext: :Conflict, runner: :Conflict, fn: :active_conflicts }.freeze,
        agenda_formation: { ext: :Curiosity, runner: :Curiosity, fn: :form_agenda }.freeze,
        consolidation_commit: { ext: :Memory, runner: :Consolidation, fn: :migrate_tier }.freeze,
        knowledge_promotion: { ext: :Apollo, runner: :Knowledge, fn: :handle_ingest }.freeze,
        dream_reflection: { ext: :Reflection, runner: :Reflection, fn: :reflect_on_dream }.freeze,
        partner_reflection: [
          { ext: :Social, runner: :Attachment, fn: :reflect_on_bonds }.freeze,
          { ext: :Social, runner: :Calibration, fn: :sync_partner_knowledge }.freeze
        ].freeze,
        dream_narration: { ext: :Narrator, runner: :Narrator, fn: :narrate }.freeze,

        # Only lex-tick's explicitly opted-in phases belong here.
        metacognition: { ext: :Metacognition, runner: :Metacognition, fn: :introspect }.freeze,
        global_workspace: { ext: :GlobalWorkspace, runner: :GlobalWorkspace, fn: :run_competition }.freeze
      }.freeze

      OPTIONAL_PHASES = %i[global_workspace metacognition].freeze
      MEMORY_METADATA_TAGS = %w[general correction episodic semantic partner_interaction prediction gaia dream_cycle
                                promoted].freeze
      PHASE_OWNERS = {
        curiosity_execution: { owner: :background, reason: :curiosity_actor }.freeze,
        dream_cycle: { owner: :background, reason: :dream_actor }.freeze,
        creativity_tick: { owner: :background, reason: :creativity_actor }.freeze,
        lucid_dream: { owner: :request, reason: :requires_explicit_dream_content }.freeze,
        epistemic_vigilance: { owner: :request, reason: :requires_real_claim }.freeze,
        predictive_processing: { owner: :event, reason: :requires_model_and_observation }.freeze,
        free_energy: { owner: :event, reason: :requires_real_belief }.freeze,
        default_mode_network: { owner: :background, reason: :idle_thought_actor }.freeze,
        prospective_memory: { owner: :event, reason: :requires_real_intention }.freeze,
        inner_speech: { owner: :request, reason: :requires_meaningful_content_consumer }.freeze,
        global_workspace: { owner: :optional_tick, reason: :explicit_opt_in }.freeze,
        metacognition: { owner: :optional_tick, reason: :explicit_opt_in }.freeze
      }.freeze

      PHASE_ARGS = {
        sensory_processing: lambda { |**ctx|
          { signals: ctx[:signals] || [],
            active_wonders: ctx.dig(:prior_results, :agenda_formation, :agenda) || [] }
        },
        emotional_evaluation: lambda { |**ctx|
          signal = decision_signal(context: ctx) || {}
          { signal: signal, source_type: signal[:source_type] || :ambient,
            human_observations: partner_observations_from(ctx: ctx) }
        },
        memory_retrieval: ->(**ctx) { { signals: decision_signals(context: ctx) } },
        knowledge_retrieval: lambda { |**ctx|
          return { skip: true, reason: :private_knowledge_query } if private_tick?(context: ctx)

          signal = decision_signal(context: ctx)
          return { skip: true, reason: :no_attended_signal } unless signal

          # Strength is not evidence that memory answers this request. Knowledge
          # retrieval remains available even when a strong trace was recalled.
          { text: signal[:value] || signal[:content],
            limit: Legion::Settings[:gaia][:knowledge][:retrieval_limit],
            min_confidence: Legion::Settings[:gaia][:knowledge][:retrieval_min_confidence],
            tags: signal[:tags],
            requesting_principal_id: signal[:principal_id] }
        },
        procedural_check: ->(**) { {} },
        prediction_engine: ->(**ctx) { prediction_args(context: ctx) },
        mesh_interface: ->(**ctx) { private_tick?(context: ctx) ? { skip: true, reason: :private_mesh } : {} },
        social_cognition: lambda { |**ctx|
          if Array(ctx[:signals]).empty? && partner_observations_from(ctx: ctx).empty?
            return { skip: true,
                     reason: :idle_no_signals }
          end

          { tick_results: ctx[:prior_results] || {},
            human_observations: partner_observations_from(ctx: ctx) }
        },
        theory_of_mind: lambda { |**ctx|
          if Array(ctx[:signals]).empty? && partner_observations_from(ctx: ctx).empty?
            return { skip: true,
                     reason: :idle_no_signals }
          end

          { tick_results: ctx[:prior_results] || {},
            human_observations: partner_observations_from(ctx: ctx) }
        },
        gut_instinct: ->(**ctx) { { valences: ctx[:valences] || [] } },
        action_selection: lambda { |**ctx|
          { tick_results: ctx[:prior_results] || {},
            cognitive_state: build_cognitive_state(
              prior_results: ctx[:prior_results] || {}, identity: ctx[:identity],
              conversation_id: ctx[:conversation_id], signals: decision_signals(context: ctx)
            ),
            bond_state: bond_state_from(ctx: ctx) }
        },
        working_memory_integration: ->(**ctx) { { prior_results: working_memory_inputs(context: ctx) } },
        memory_consolidation: ->(**) { { skip: true, status: :deferred, reason: :background_decay_actor } },
        homeostasis_regulation: ->(**ctx) { { tick_results: homeostasis_inputs(context: ctx) } },
        post_tick_reflection: lambda { |**ctx|
          return { tick_results: ctx[:prior_results] || {} } unless private_tick?(context: ctx)

          metrics = private_metrics(context: ctx)
          return { skip: true, reason: :no_measurements } if metrics.empty?

          { tick_results: metrics, enhance: false }
        },
        memory_audit: ->(**ctx) { { signals: decision_signals(context: ctx) } },
        association_walk: ->(**ctx) { association_args(context: ctx) },
        contradiction_resolution: ->(**) { {} },
        agenda_formation: ->(**) { {} },
        consolidation_commit: ->(**) { { skip: true, status: :deferred, reason: :background_consolidation_actor } },
        knowledge_promotion: lambda { |**ctx|
          if private_tick?(context: ctx)
            return { skip: true, status: :unavailable, reason: :private_promotion_unsupported }
          end

          content = build_promotion_content(prior_results: ctx[:prior_results] || {})
          return { skip: true } if content.nil?

          { content: content, content_type: :observation, tags: %w[dream_cycle promoted],
            source_agent: 'gaia', source_channel: 'dream_cycle' }
        },
        dream_reflection: ->(**ctx) { dream_arguments(context: ctx, phase: :dream_reflection) },
        partner_reflection: lambda { |**ctx|
          { tick_results: private_metrics(context: ctx), bond_summary: {} }
        },
        dream_narration: ->(**ctx) { dream_arguments(context: ctx, phase: :dream_narration) },

        metacognition: lambda { |**ctx|
          results = ctx[:prior_results] || {}
          unless meaningful_result?(result: results[:post_tick_reflection])
            return { skip: true, status: :deferred,
                     reason: :no_meaningful_reflection }
          end

          { tick_results: results, subsystem_states: demonstrated_capabilities(results: results) }
        },
        global_workspace: ->(**) { {} }
      }.freeze

      @previous_reflection = {}
      @previous_reflection_mutex = Mutex.new

      module_function

      # The public dream reads only completed phase summaries. An idle personal
      # dream starts from a fresh Mind projection and never passes phase payloads,
      # retained sensory input or bond data to a provider.
      def dream_arguments(context:, phase:, **)
        prior = context[:prior_results] || {}
        dream = context[:dream]
        if private_tick?(context: context)
          unless dream && context[:identity] && context[:identity] == dream[:identity] && dream[:scope] &&
                 Array(context[:signals]).empty? && Array(context[:partner_observations]).empty?
            return { skip: true, reason: :private_generation }
          end

          results = {}
          evidence = dream[:evidence]
        else
          results = prior.slice(:agenda_formation, :contradiction_resolution, :dream_reflection)
          summaries = memory_traces(result: prior[:memory_audit]).filter_map do |trace|
            payload = trace[:content_payload]
            payload[:summary] if payload.is_a?(Hash)
          end
          evidence = { memories: summaries }
        end

        current = Legion::Extensions::Agentic::Language::Helpers::Dream.collect(
          tick_results: results, evidence: evidence
        )
        return { skip: true, reason: :no_dream_content } if current.empty?
        return { dream_results: { evidence: current }, enhance: context[:identity].nil? } if phase == :dream_reflection

        { tick_results: results.slice(:dream_reflection), cognitive_state: { source: :dream, evidence: current },
          dream_scope: dream&.dig(:scope) }
      end

      # Retrieval can publish an AMQP query or request embeddings. Classify
      # before building its arguments, including raw signals dropped by attention.
      def private_tick?(context:, **)
        return true if private_input?(input: context) || Array(context[:partner_observations]).any?
        return true if Array(context[:signals]).any? { |signal| private_input?(input: signal) }
        return true if decision_signals(context: context).any? { |signal| private_input?(input: signal) }
        return true if Legion::Apollo::Helpers::GaiaState.reserved_tags?(tags: context[:memory_domain_tags])

        private_history?(results: context[:prior_results] || {})
      end

      def private_history?(results:, **)
        return true if results.dig(:partner_reflection, :partner_bond)
        return true if results.values.any? { |item| private_input?(input: item) }
        return true if Array(results.dig(:agenda_formation, :agenda)).any? { |item| private_input?(input: item) }
        return true if Array(results.dig(:contradiction_resolution, :conflicts)).any? do |item|
          private_input?(input: item)
        end

        %i[memory_retrieval memory_audit].any? do |phase|
          memory_traces(result: results[phase]).any? { |trace| private_trace?(trace: trace) }
        end
      end

      def private_input?(input:, **)
        return false unless input.is_a?(Hash)
        return true if Legion::Apollo::Helpers::GaiaState.restricted?(payload: input)
        return true if Legion::Apollo::Helpers::GaiaState.reserved_tags?(tags: input[:domain])

        [input, input[:metadata], input[:context]].grep(Hash).any? do |layer|
          layer[:identity] || layer[:principal_id] || layer[:source_type].to_s == 'human_direct' ||
            layer[:private] || layer[:incognito] || %w[private local team].include?(layer[:access_scope].to_s.downcase)
        end
      end

      def private_trace?(trace:, **)
        Legion::Apollo::Helpers::GaiaState.reserved_tags?(tags: trace[:domain_tags]) ||
          private_input?(input: trace) || private_input?(input: trace[:content_payload])
      end

      def private_metrics(context:, **)
        Legion::Extensions::Agentic::Self::TickMetrics.extract(tick_results: context[:prior_results])
      end

      def homeostasis_inputs(context:, **)
        results = (context[:prior_results] || {}).dup
        prediction = results.delete(:prediction_engine)
        # Older regulators use confidence when accuracy is absent. Leave this
        # setpoint unobserved until we have real outcomes for the current domain.
        if meaningful_result?(result: prediction) && measured_accuracy?(measurement: prediction)
          results[:prediction_engine] = prediction.slice(:accuracy, :total_outcomes)
        end
        results
      end

      def previous_reflection(identity: nil, conversation_id: nil, **)
        @previous_reflection_mutex.synchronize { @previous_reflection[[identity, conversation_id]] || {} }
      end

      def capture_tick_results(results:, identity: nil, conversation_id: nil, **)
        return unless results.is_a?(Hash)

        reflection = normalize_phase_result(value: results[:post_tick_reflection])
        return unless meaningful_result?(result: reflection)

        @previous_reflection_mutex.synchronize do
          @previous_reflection[[identity, conversation_id]] = reflection
        end
      end

      def forget_identity!(identity:, **)
        @previous_reflection_mutex.synchronize { @previous_reflection.delete_if { |(owner, _), _| owner == identity } }
      end

      def build_cognitive_state(prior_results:, identity: nil, conversation_id: nil, signals: [], **)
        state = {
          curiosity: extract_curiosity_state(prior_results: prior_results),
          reflection: extract_reflection_state(identity: identity, conversation_id: conversation_id),
          prediction: extract_prediction_state(prior_results: prior_results),
          mesh: extract_mesh_state(prior_results: prior_results),
          trust: extract_trust_state(prior_results: prior_results),
          emotion: extract_emotion_state(prior_results: prior_results),
          gut: prior_results[:gut_instinct]
        }
        selection = prior_results.dig(:global_workspace, :broadcast, :content)
        signal = selection.is_a?(Hash) ? selection[:signal] : signals.first
        traces = memory_traces(result: prior_results[:memory_retrieval])
        selected_trace = selection[:trace] if selection.is_a?(Hash)
        traces = [selected_trace] if selected_trace.is_a?(Hash)
        apply_attended_signal!(state: state, signal: signal)
        apply_memory_influence!(state: state, traces: traces, selected_trace: selected_trace)
        state.merge(attention: signal, memory: traces, workspace: selection)
      end

      def apply_attended_signal!(state:, signal:, **)
        return unless signal.is_a?(Hash)

        state[:curiosity].merge!(
          top_question: signal[:value] || signal[:content],
          top_domain: signal[:domain] || Array(signal[:tags]).first || :general
        )
        score = signal[:attention_score] || signal[:salience]
        state[:emotion][:arousal] = [state[:emotion][:arousal], score.to_f.clamp(0.0, 1.0)].max if score
      end

      def apply_memory_influence!(state:, traces:, selected_trace:, **)
        if selected_trace.is_a?(Hash)
          payload = selected_trace[:content_payload]
          content = payload.is_a?(Hash) ? payload[:corrected_constraint] || payload[:content] : payload
          state[:curiosity][:top_question] = content if content.is_a?(String)
        end
        corrections = traces.count { |trace| Array(trace[:domain_tags]).map(&:to_s).include?('correction') }
        return unless corrections.positive?

        state[:reflection] = state[:reflection].merge(
          pending_adaptations: corrections,
          recent_severity: :correction,
          health: [state[:reflection].fetch(:health, 1.0), 0.5].min
        )
      end

      def extract_curiosity_state(prior_results:, **)
        wmi = prior_results[:working_memory_integration] || {}
        {
          intensity: wmi[:curiosity_intensity] || 0.0,
          active_count: wmi[:active_count] || 0,
          top_question: wmi.dig(:top_wonders, 0, :question),
          top_domain: :general
        }
      end

      def extract_reflection_state(identity: nil, conversation_id: nil, **)
        refl = previous_reflection(identity: identity, conversation_id: conversation_id)
        return {} if refl.nil? || refl.empty?

        new_refls = refl[:new_reflections]
        severity = new_refls.is_a?(Array) ? new_refls.last&.dig(:severity) : nil

        {
          health: refl[:cognitive_health] || 1.0,
          pending_adaptations: refl[:reflections_generated] || 0,
          recent_severity: severity
        }
      end

      def extract_prediction_state(prior_results:, **)
        pred = prior_results[:prediction_engine] || {}
        return {} if pred[:status] == :skipped || pred.empty?

        { confidence: pred[:confidence] || 1.0 }
      end

      def extract_mesh_state(prior_results:, **)
        mesh = prior_results[:mesh_interface] || {}
        return {} if mesh[:status] == :skipped || mesh.empty?

        { peer_count: mesh[:online] || mesh[:total] || 0 }
      end

      def extract_trust_state(prior_results:, **)
        social = prior_results[:social_cognition] || {}
        updates = social[:reputation_updates]
        return {} unless updates.is_a?(Array) && !updates.empty?

        composites = updates.filter_map { |u| u[:composite] }
        return {} if composites.empty?

        { avg_composite: composites.sum.to_f / composites.size }
      end

      def extract_emotion_state(prior_results:, **)
        gut = prior_results[:gut_instinct] || {}
        { arousal: gut[:arousal] || 0.0 }
      end

      # Discovery accepts operator-installed runners, including domains which
      # may be added or removed between calls to Registry#rediscover.
      def resolve_runner_class(ext_sym:, runner_sym:, **)
        # Check core library namespace first (e.g., Legion::Apollo)
        core = core_library_runner(ext_sym: ext_sym, runner_sym: runner_sym)
        return core if core

        # Then check extensions namespace
        ext_mod = locate_ext_mod(ext_sym: ext_sym)
        return deep_agentic_runner(ext_sym: ext_sym, runner_sym: runner_sym) unless ext_mod

        flat_runner(ext_mod: ext_mod, runner_sym: runner_sym) ||
          subdomain_runner(ext_mod: ext_mod, runner_sym: runner_sym)
      end

      def core_library_runner(ext_sym:, runner_sym:, **)
        return nil unless Legion.const_defined?(ext_sym, false)

        mod = Legion.const_get(ext_sym, false)
        return nil unless mod.is_a?(Module)

        flat_runner(ext_mod: mod, runner_sym: runner_sym)
      end

      def deep_agentic_runner(ext_sym:, runner_sym:, **)
        Legion::Extensions::Agentic.constants(false).each do |domain_const|
          domain_mod = Legion::Extensions::Agentic.const_get(domain_const, false)
          next unless domain_mod.is_a?(Module) && domain_mod.const_defined?(ext_sym, false)

          sub_mod = domain_mod.const_get(ext_sym, false)
          next unless sub_mod.is_a?(Module) && sub_mod.const_defined?(:Runners, false)

          runners_mod = sub_mod.const_get(:Runners, false)
          return runners_mod.const_get(runner_sym, false) if runners_mod.const_defined?(runner_sym, false)
        end
        nil
      end

      def locate_ext_mod(ext_sym:, **)
        if Legion::Extensions.const_defined?(ext_sym, false)
          Legion::Extensions.const_get(ext_sym, false)
        elsif Legion::Extensions::Agentic.const_defined?(ext_sym, false)
          Legion::Extensions::Agentic.const_get(ext_sym, false)
        end
      end

      def flat_runner(ext_mod:, runner_sym:, **)
        return nil unless ext_mod.const_defined?(:Runners, false)

        runners_mod = ext_mod.const_get(:Runners, false)
        runners_mod.const_get(runner_sym, false) if runners_mod.const_defined?(runner_sym, false)
      end

      def subdomain_runner(ext_mod:, runner_sym:, **)
        ext_mod.constants(false).each do |sub_const|
          sub_mod = ext_mod.const_get(sub_const, false)
          next unless sub_mod.is_a?(Module) && sub_mod.const_defined?(:Runners, false)

          runners_mod = sub_mod.const_get(:Runners, false)
          return runners_mod.const_get(runner_sym, false) if runners_mod.const_defined?(runner_sym, false)
        end
        nil
      end

      def mappings_for(value:, **)
        value.is_a?(Array) ? value : [value]
      end

      def normalize_phase_result(value:, **)
        return value unless value.is_a?(Array)

        members = value.map { |item| item.is_a?(Hash) ? item : { value: item } }
        return { status: :skipped, meaningful: false, reason: :empty_result } if members.empty?
        return members.first if members.size == 1

        status = combined_phase_status(members: members)
        # Retain the first (primary) provider's fields. Secondary failures and
        # overlapping fields remain visible rather than overwriting its result.
        payload = members.reverse_each.with_object({}) { |item, merged| merged.merge!(item) }
        payload.merge(handlers: members, status: status, success: status == :completed,
                      meaningful: members.any? { |item| meaningful_result?(result: item) })
      end

      def combined_phase_status(members:, **)
        statuses = members.map { |item| phase_status(result: item) }
        return :failed if statuses.include?(:failed)
        return :completed if statuses.all? { |status| status == :completed }
        return :partial if statuses.intersect?(%i[completed partial])
        return :unavailable if statuses.include?(:unavailable)
        return :deferred if statuses.include?(:deferred)

        :skipped
      end

      def normalize_prior_results(results:, **)
        return {} unless results.is_a?(Hash)

        results.transform_values { |value| normalize_phase_result(value: value) }
      end

      def build_phase_handlers(runner_instances:, identity: nil, phase_state: { signals: {} }, **)
        PHASE_MAP.each_with_object({}) do |(phase, value), handlers|
          handler = build_phase_handler(phase: phase, value: value, runner_instances: runner_instances,
                                        identity: identity, phase_state: phase_state)
          handlers[phase] = handler if handler
        end
      end

      def build_phase_handler(phase:, value:, runner_instances:, identity: nil, phase_state: { signals: {} }, **)
        return if value.nil?

        active = active_phase_mappings(value: value, runner_instances: runner_instances)
        return unless phase == :identity_entropy_check || active.any? { |handler| handler[:instance] }

        lambda { |state:, signals:, prior_results:, **context|
          timed_phase_result(phase: phase) do
            if context[:identity] && context[:identity] != identity
              next { status: :unavailable, reason: :identity_mismatch }
            end

            context = context.merge(identity: identity || context[:identity], runner_instances: runner_instances)
            conversation = context[:conversation_id]
            if phase == :memory_audit && Array(signals).empty?
              trim_signal_history!(history: phase_state[:signals])
              signals = phase_state[:signals][conversation] || []
            end
            result = execute_phase_handler(
              active: active, arg_builder: PHASE_ARGS[phase], phase: phase, state: state,
              signals: signals, prior_results: prior_results, context: context
            )
            if phase == :sensory_processing && meaningful_result?(result: result) && result[:filtered].is_a?(Array)
              history = phase_state[:signals]
              history.delete(conversation)
              history[conversation] = result[:filtered]
              trim_signal_history!(history: history)
            end
            result
          end
        }
      end

      def trim_signal_history!(history:, **)
        limit = Legion::Settings[:gaia][:tick][:signal_history_capacity]
        (history.size - limit).times { history.shift }
      end
      private_class_method :trim_signal_history!

      def active_phase_mappings(value:, runner_instances:, **)
        mappings_for(value: value).filter_map do |mapping|
          active_phase_mapping(mapping: mapping, runner_instances: runner_instances)
        end
      end

      # A discovered plugin may implement only a subset of the phase map.
      def active_phase_mapping(mapping:, runner_instances:, **)
        instance_key = :"#{mapping[:ext]}_#{mapping[:runner]}"
        instance = runner_instances[instance_key]
        instance = nil unless instance.respond_to?(mapping[:fn])
        { instance: instance, fn: mapping[:fn], key: instance_key }
      end

      def execute_phase_handler(active:, arg_builder:, phase:, state:, signals:, prior_results:, context:, **)
        normalized_results = normalize_prior_results(results: prior_results)
        ctx = phase_handler_context(state: state, signals: signals, normalized_results: normalized_results,
                                    prior_results: prior_results, context: context)
        return identity_entropy_check(context: ctx) if phase == :identity_entropy_check

        args = arg_builder ? arg_builder.call(**ctx) : {}
        skipped_result = skipped_phase_result(args: args)
        return skipped_result if skipped_result

        results = active.map do |handler|
          timed_phase_result(phase: phase) do
            result = invoke_phase_runner(phase: phase, handler: handler, args: args, context: ctx)
            result = result.merge(provider: handler[:key]) if result.is_a?(Hash)
            result
          end
        end
        normalize_phase_result(value: results)
      end

      def identity_entropy_check(context:, **)
        unless Legion::Gaia::Mind::Store.valid_id?(value: context[:identity])
          return { status: :skipped, reason: :authenticated_identity_required }
        end
        return { status: :skipped, reason: :mind_unavailable } unless Legion::Gaia.mind

        result = Legion::Gaia.identity_check(identity: context[:identity], signals: context[:signals],
                                             prior_results: context[:prior_results])
        return { status: :skipped, reason: :no_observations } unless result.is_a?(Hash) && !result.empty?
        return result unless phase_status(result: result) == :completed
        unless result[:observation_count].is_a?(Integer) && result[:observation_count].positive?
          return { status: :skipped, reason: :no_observations }
        end

        result
      end

      def timed_phase_result(phase:, **)
        started_at = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
        result = yield
        annotate_phase_result(result: result, status: phase_status(result: result), started_at: started_at)
      rescue FrozenError
        raise
      rescue RuntimeError, *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.phase_wiring.phase_handler', phase: phase)
        annotate_phase_result(result: { error: e.class.name }, status: :failed, started_at: started_at)
      end

      def annotate_phase_result(result:, status:, started_at:, **)
        elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started_at) * 1000.0).round(3)
        payload = result.is_a?(Hash) ? result.dup : { value: result }
        payload[:runner_status] = payload[:status] if payload[:status] && payload[:status] != status
        payload[:status] = status
        payload[:meaningful] = status == :completed unless payload.key?(:meaningful)
        payload[:elapsed_ms] = elapsed_ms
        payload
      end

      def phase_status(result:, **)
        return :skipped unless result.is_a?(Hash) && !result.empty?
        return :failed if result[:error] || %i[error failed failure timeout].include?(result[:status])
        return :deferred if result[:deferred]
        return :skipped if result[:skip] || result[:skipped] || result[:status] == :no_result
        return result[:status] if %i[unavailable deferred skipped partial no_handler
                                     budget_skipped].include?(result[:status])
        return :skipped if %i[no_winner below_threshold missing_trace_ids no_candidates].include?(result[:reason])
        return :failed if result[:success] == false
        return :skipped if empty_phase_result?(result: result)
        return :skipped if (result.keys - %i[success status elapsed_ms provider
                                             reason]).empty? && result[:status] != :completed

        :completed
      end

      def empty_phase_result?(result:, **)
        return true if result[:meaningful] == false || result[:found] == false || result[:resolved] == false
        return true if result[:linked] == false && !result[:coactivated]

        %i[traces filtered agenda conflicts].any? do |key|
          result[key].is_a?(Array) && result[key].empty?
        end
      end

      def meaningful_result?(result:, **)
        result.is_a?(Hash) && phase_status(result: result) == :completed && result[:meaningful] != false
      end

      # An operator may register a runner with just a subset of these operations.
      # A catch-all ** is never proof that the runner honors an ownership boundary.
      def supports_keyword?(runner:, method_name:, keyword:, **)
        if runner.is_a?(Legion::Gaia::RunnerHost)
          return runner.supports_keyword?(method_name: method_name, keyword: keyword)
        end
        return false unless runner.respond_to?(method_name)

        runner.method(method_name).parameters.any? { |kind, name| %i[key keyreq].include?(kind) && name == keyword }
      end

      def invoke_phase_runner(phase:, handler:, args:, context:, **)
        runner = handler[:instance]
        return { status: :unavailable, reason: :missing_handler } unless runner

        unavailable = runner_unavailability(runner: runner, method_name: handler[:fn], args: args, context: context)
        return unavailable if unavailable

        case phase
        when :prediction_engine
          run_prediction(runner: runner, args: args)
        when :dream_reflection, :dream_narration
          run_dream_phase(phase: phase, handler: handler, args: args, context: context)
        when :post_tick_reflection
          if args[:enhance] == false && !supports_keyword?(runner: runner, method_name: :reflect, keyword: :enhance)
            return { status: :unavailable, reason: :local_reflection_unsupported }
          end

          runner.reflect(**args)
        when :memory_retrieval, :memory_audit
          retrieve_relevant_memory(runner: runner, context: context, audit: phase == :memory_audit)
        when :global_workspace
          compete_for_workspace(runner: runner, context: context)
        when :association_walk
          associate_memory(runner: runner, args: args, context: context)
        else
          result = normalize_phase_result(value: runner.public_send(handler[:fn], **args, identity: context[:identity]))
          annotate_provider_result(phase: phase, result: result, context: context)
        end
      end

      def run_dream_phase(phase:, handler:, args:, context:, **)
        runner = handler[:instance]
        keyword = phase == :dream_reflection ? :enhance : :dream_scope
        if context[:identity] && !supports_keyword?(runner: runner, method_name: handler[:fn], keyword: keyword)
          return { status: :unavailable, reason: :scoped_dream_unsupported }
        end

        if context[:dream] && phase == :dream_narration
          return runner.narrate(**args, identity: context[:identity]) { |record| context[:dream][:record] = record }
        end

        runner.public_send(handler[:fn], **args, identity: context[:identity])
      end

      def runner_unavailability(runner:, method_name:, args:, context:, **)
        if %i[reflect_on_bonds sync_partner_knowledge].include?(method_name) && context[:identity].nil?
          return { status: :unavailable, reason: :authenticated_identity_required }
        end
        if context[:identity] && %i[reflect_on_bonds sync_partner_knowledge predict].include?(method_name) &&
           !supports_keyword?(runner: runner, method_name: method_name, keyword: :identity)
          return { status: :unavailable, reason: :identity_scope_unsupported }
        end
        # Preference extraction is a background LLM operation, never recursive
        # work on the cognitive heartbeat.
        return { status: :deferred, reason: :background_partner_knowledge } if method_name == :sync_partner_knowledge
        if method_name == :predict && args[:description] &&
           !%i[description context].all? do |keyword|
             supports_keyword?(runner: runner, method_name: :predict, keyword: keyword)
           end
          return { status: :unavailable, reason: :stated_prediction_unsupported }
        end
        if method_name == :predict && context[:identity] && !scoped_runner_api?(runner: runner, methods: [:predict])
          return { status: :unavailable, reason: :identity_scope_unsupported }
        end

        nil
      end

      def measured_accuracy?(measurement:, **)
        return false unless measurement.is_a?(Hash) && measurement[:success] != false && !measurement[:error]

        count = measurement[:total_outcomes]
        accuracy = measurement[:accuracy]
        count.is_a?(Integer) && count.positive? && accuracy.is_a?(Numeric) &&
          accuracy.finite? && accuracy.between?(0, 1)
      end

      def prediction_measurement(runner:, args:, **)
        return unless args[:agent_id] && args[:domain]
        return unless scoped_runner_api?(runner: runner, methods: [:prediction_accuracy])
        return unless supports_keyword?(runner: runner, method_name: :prediction_accuracy, keyword: :domain)

        measurement = runner.prediction_accuracy(agent_id: args[:agent_id], identity: args[:identity],
                                                 domain: args[:domain])
        measurement.slice(:accuracy, :total_outcomes) if measured_accuracy?(measurement: measurement)
      end

      def run_prediction(runner:, args:, **)
        measurement = prediction_measurement(runner: runner, args: args)
        if measurement
          # A uniform beta prior keeps a single hit or miss from forcing certainty.
          count = measurement[:total_outcomes]
          args = args.merge(confidence: ((measurement[:accuracy] * count) + 1.0) / (count + 2))
        end
        result = normalize_phase_result(value: runner.predict(**args))
        return result unless result.is_a?(Hash)

        if args[:agent_id]
          result = result.slice(:prediction_id, :confidence, :actionable, :status, :success, :reason, :error)
          result = result.merge(measurement) if measurement
        end
        claim = args.dig(:context, :prediction_claim)
        result.merge(prediction_kind: claim ? :stated_claim : :heuristic, outcome_verifiable: !claim.nil?,
                     prediction_claim: claim, context_key: args.dig(:context, :context_key))
      end

      def annotate_provider_result(phase:, result:, context:, **)
        return result unless result.is_a?(Hash)

        case phase
        when :action_selection
          meaningful = !Array(result[:new_intentions]).empty? || result[:current_intention].is_a?(Hash) ||
                       result[:proactive_outreach].is_a?(Hash)
          result.merge(meaningful: meaningful, task_completed: false, outcome: :intention_proposed,
                       context_key: decision_signal(context: context)&.dig(:context_key))
        when :metacognition
          prior = context[:prior_results]
          result.merge(demonstrated_capabilities: demonstrated_capabilities(results: prior),
                       cognitive: { health: prior.dig(:post_tick_reflection, :cognitive_health),
                                    attention: prior[:sensory_processing], prediction: prior[:prediction_engine] })
        else
          result
        end
      end

      def prediction_args(context:, **)
        signal = decision_signal(context: context)
        return { skip: true, reason: :no_attended_signal } unless signal

        request = context[:prediction_request]
        claim = prediction_claim(request: request)
        return { skip: true, status: :unavailable, reason: :invalid_prediction_request } if !request.nil? && !claim
        if claim && (context[:identity].to_s.strip.empty? || context[:exchange_id].to_s.strip.empty?)
          return { skip: true, status: :unavailable, reason: :prediction_correlation_required }
        end

        unless private_tick?(context: context)
          return { mode: :functional_mapping,
                   context: context.slice(:conversation_id, :exchange_id).merge(signal: signal) }
        end

        scope = private_runner_scope(identity: context[:identity])
        return { skip: true, status: :unavailable, reason: :identity_scope_unsupported } unless scope
        unless signal.values_at(:identity, :principal_id).compact.all? { |owner| owner == scope[:identity] }
          return { skip: true, status: :unavailable, reason: :identity_mismatch }
        end

        key = signal[:context_key] || 'global'
        domain = prediction_domain(domain: claim&.dig(:domain) || signal[:domain], context_key: key)
        # A prediction provider can outlive its Legion::Gaia::RunnerHost. Pass correlation and
        # a typed comparison only, never the original words or recalled traces.
        payload = context.slice(:conversation_id, :exchange_id).merge(context_key: key, domain: domain)
        args = scope.merge(mode: :functional_mapping, context: payload, domain: domain)
        if claim
          args[:description] = 'Stated outcome'
          expected = prediction_value(value: claim[:expected_outcome], exchange_id: context[:exchange_id])
          payload[:prediction_claim] = { domain: domain, description: args[:description], expected_outcome: expected }
        end
        args
      end

      def prediction_domain(domain:, context_key:, **)
        label = domain.to_s.strip.downcase
        return if label.empty?
        return label if context_key == 'global' && label.match?(/\A[a-z][a-z0-9_]{0,63}\z/)

        "scope_#{Digest::SHA256.hexdigest(Legion::JSON.dump([context_key, label]))[0, 56]}"
      end

      def prediction_value(value:, exchange_id:, **)
        return value unless value.is_a?(String)

        Digest::SHA256.hexdigest(Legion::JSON.dump([exchange_id, value.strip]))
      end

      def prediction_claim(request:, **)
        return unless request.is_a?(Hash)
        return unless request[:domain].is_a?(String) || request[:domain].is_a?(Symbol)
        return if request[:domain].to_s.strip.empty?
        return unless request[:description].is_a?(String) && !request[:description].strip.empty?
        return unless comparable_outcome?(value: request[:expected_outcome])

        expected = request[:expected_outcome]
        { domain: request[:domain].to_s.strip, description: request[:description].strip,
          expected_outcome: expected.is_a?(String) ? expected.strip : expected }
      end

      def comparable_outcome?(value:, **)
        case value
        when String then !value.strip.empty?
        when Float then value.finite?
        when Integer, TrueClass, FalseClass then true
        else false
        end
      end

      def working_memory_inputs(context:, **)
        results = (context[:prior_results] || {}).dup
        memory = results[:memory_retrieval]
        return results unless memory.is_a?(Hash)

        if meaningful_result?(result: memory) || memory[:reason] == :no_candidates
          results[:memory_retrieval] = memory.merge(traces: memory_traces(result: memory))
        else
          results.delete(:memory_retrieval)
        end
        results
      end

      def decision_signals(context:, **)
        attention = context.dig(:prior_results, :sensory_processing)
        return Array(context[:signals]).grep(Hash) unless attention.is_a?(Hash)
        return [] unless meaningful_result?(result: attention)
        return attention[:filtered] if attention[:filtered].is_a?(Array)

        []
      end

      def decision_signal(context:, **)
        signals = decision_signals(context: context)
        signals.find { |signal| signal[:source_type] == :human_direct } || signals.first
      end

      def memory_traces(result:, **)
        return [] unless result.is_a?(Hash) && meaningful_result?(result: result)

        Array(result[:traces]).filter_map do |entry|
          next unless entry.is_a?(Hash)

          entry[:trace].is_a?(Hash) ? entry[:trace] : entry
        end
      end

      def memory_owners(trace:, **)
        Array(trace[:domain_tags]).map(&:to_s).grep(/\A(?:partner|owner):/i).sort
      end

      def trace_authorized?(trace:, scope:, conversation_id:, context_key: 'global', **)
        return false unless trace.is_a?(Hash) && trace[:trace_id]
        return false if scope[:agent_id] && trace[:partition_id] && trace[:partition_id] != scope[:agent_id]
        return false unless matching_trace_context?(trace: trace, scope: scope,
                                                    conversation_id: conversation_id, context_key: context_key)

        owners = memory_owners(trace: trace)
        return !private_trace?(trace: trace) unless scope[:identity]
        return false if owners.empty?

        (owners - ["partner:#{scope[:identity]}", "owner:#{scope[:identity]}"]).empty?
      end

      def matching_trace_context?(trace:, scope:, conversation_id:, context_key:, **)
        layers = [trace, trace[:content_payload]].grep(Hash)
        projects = layers.filter_map { |layer| layer[:context_key] }
        return false if scope[:identity] && projects.empty? && context_key != 'global'
        return false unless projects.all? { |key| key == context_key }

        threads = layers.filter_map { |layer| layer[:conversation_id] }
        return false if threads.empty? && Array(trace[:domain_tags]).intersect?(%w[partner_interaction correction])
        return false unless threads.all? { |thread| thread.to_s == conversation_id.to_s }

        layers.all? do |layer|
          owners = layer.values_at(:identity, :principal_id, :owner_id).compact
          owners.all? { |owner| owner.to_s == scope[:identity].to_s }
        end
      end

      def private_runner_scope(identity:, **)
        return unless Legion::Gaia::Mind::Store.valid_id?(value: identity)
        return if Legion::Gaia::BondRegistry.blocked?(identity: identity)

        agent_id = Legion::Gaia.agent_id
        return unless Legion::Gaia::Mind::Store.valid_id?(value: agent_id)

        { agent_id: agent_id, identity: identity }
      end

      def scoped_runner_api?(runner:, methods:, **)
        methods.all? do |method_name|
          %i[agent_id identity].all? do |keyword|
            supports_keyword?(runner: runner, method_name: method_name, keyword: keyword)
          end
        end
      end

      def memory_domains(signals:, **)
        signals.flat_map { |signal| [signal[:domain], *Array(signal[:tags])] }
               .compact.map(&:to_s).reject do |tag|
          tag.empty? || tag.match?(/\A(?:partner|owner):/i) || MEMORY_METADATA_TAGS.include?(tag)
        end.uniq
      end

      def current_turn_trace?(trace:, query:, **)
        payload = trace[:content_payload]
        return false unless payload.is_a?(Hash)

        query[:exchange_ids].include?(payload[:exchange_id].to_s) ||
          query[:exchange_ids].include?(payload[:observed_exchange_id].to_s) ||
          query[:frame_ids].include?(payload[:frame_id].to_s) || query[:frame_ids].include?(payload[:feedback_id].to_s)
      end

      def relevant_trace?(trace:, query:, **)
        return false if current_turn_trace?(trace: trace, query: query)
        return true if Array(trace[:domain_tags]).map(&:to_s).intersect?(query[:domains])

        payload = trace[:content_payload]
        content = if payload.is_a?(Hash)
                    payload.values_at(:content, :text, :value, :summary, :corrected_constraint).join(' ')
                  else
                    payload.to_s
                  end
        content.downcase.scan(/[[:alnum:]]+/).intersect?(query[:terms])
      end

      def memory_query(context:, audit:, **)
        signals = decision_signals(context: context)
        policy = Legion::Settings[:gaia][:knowledge]
        domains = memory_domains(signals: signals) | memory_domains(signals: [{ tags: context[:memory_domain_tags] }])
        terms = signals.flat_map do |signal|
          (signal[:value] || signal[:content]).to_s.downcase.scan(/[[:alnum:]]+/)
        end.uniq
        terms.select! { |term| term.length >= policy[:min_term_length] }
        setting = audit ? :memory_audit_limit : :memory_retrieval_limit
        # An idle audit can use a prior turn as its search cue. Only live turns
        # have freshly written observations to exclude from historical recall.
        current = audit ? [] : signals
        exchange_ids = [context[:exchange_id], *current.filter_map { |signal| signal[:exchange_id] }]
        frame_ids = current.filter_map { |signal| signal[:frame_id] }.map(&:to_s).reject(&:empty?)
        { domains: domains.first(policy[:memory_domain_limit]), terms: terms,
          exchange_ids: exchange_ids.map(&:to_s).reject(&:empty?),
          conversation_id: context[:conversation_id], context_key: signals.first&.dig(:context_key) || 'global',
          frame_ids: frame_ids,
          limit: policy[setting].to_i.clamp(1, 100) }
      end

      def retrieve_relevant_memory(runner:, context:, audit:, **)
        unless supports_keyword?(runner: runner, method_name: :retrieve_by_domain, keyword: :domain_tag) &&
               supports_keyword?(runner: runner, method_name: :retrieve_ranked, keyword: :trace_ids)
          return { status: :unavailable, reason: :authorized_candidate_api_unavailable }
        end

        query = memory_query(context: context, audit: audit)
        identity = context[:identity]
        if query[:domains].empty? && (!identity || query[:terms].empty?)
          return { status: :skipped, reason: :no_relevant_query, traces: [] }
        end

        scopes = []
        public_scope = {}
        if private_tick?(context: context)
          scope = private_runner_scope(identity: identity)
          unless scope && scoped_runner_api?(runner: runner, methods: %i[retrieve_by_domain retrieve_ranked])
            return { status: :unavailable, reason: :identity_scope_unsupported }
          end

          scopes << scope
          public_scope = scope.slice(:agent_id)
        end
        # Supplying the agent alone selects this agent's local public rows.
        # An unscoped memory backend may be a shared database or remote cache.
        scopes << public_scope unless query[:domains].empty?
        results = scopes.map { |scope| ranked_memory_for(runner: runner, query: query, scope: scope) }
        merge_memory_results(results: results, query: query)
      end

      def merge_memory_results(results:, query:, **)
        failure = results.find { |item| item[:status] }
        return failure if failure

        ranked = results.flat_map { |item| item[:traces] }.sort_by { |item| -item[:score].to_f }.first(query[:limit])
        return { status: :skipped, reason: :no_candidates, traces: [], domain: query[:domains].first } if ranked.empty?

        { success: true, traces: ranked, count: ranked.size, domain: query[:domains].first,
          context_key: query[:context_key],
          candidate_count: results.sum { |result| result[:candidate_count] } }
      end

      def memory_failure(result:, **)
        return { status: :failed, reason: :invalid_memory_response, traces: [] } unless result.is_a?(Hash)

        status = phase_status(result: result)
        return if %i[completed skipped].include?(status)

        { status: status, reason: result[:reason] || :memory_query_failed, traces: [] }
      end

      def ranked_memory_for(runner:, query:, scope:, **)
        selectors = query[:domains]
        selectors += ["partner:#{scope[:identity]}", "owner:#{scope[:identity]}"] if scope[:identity]
        # One current-turn echo must not crowd out the only historical candidate.
        limit = query[:limit] + (query[:exchange_ids].empty? ? 0 : 1)
        candidates = selectors.flat_map do |domain|
          result = runner.retrieve_by_domain(domain_tag: domain, limit: limit, **scope)
          failure = memory_failure(result: result)
          return failure if failure

          meaningful_result?(result: result) ? Array(result[:traces]) : []
        end
        ids = candidates.filter_map do |trace|
          next unless trace_authorized?(trace: trace, scope: scope, conversation_id: query[:conversation_id],
                                        context_key: query[:context_key])

          trace[:trace_id] if relevant_trace?(trace: trace, query: query)
        end
        ids = ids.uniq.first(query[:limit])
        return { traces: [], candidate_count: 0 } if ids.empty?

        rank_authorized_memory(runner: runner, ids: ids, query: query, scope: scope)
      end

      def rank_authorized_memory(runner:, ids:, query:, scope:, **)
        result = runner.retrieve_ranked(trace_ids: ids, **scope)
        failure = memory_failure(result: result)
        return failure if failure
        return { traces: [], candidate_count: ids.size } unless meaningful_result?(result: result)

        ranked = Array(result[:traces]).select do |entry|
          trace = entry.is_a?(Hash) && entry[:trace]
          trace_authorized?(trace: trace, scope: scope, conversation_id: query[:conversation_id],
                            context_key: query[:context_key]) &&
            ids.include?(trace[:trace_id]) &&
            !current_turn_trace?(trace: trace, query: query)
        end
        { traces: ranked, candidate_count: ids.size }
      end

      def association_args(context:, **)
        traces = memory_traces(result: context.dig(:prior_results, :memory_audit))
        private_scope = private_runner_scope(identity: context[:identity])
        if private_tick?(context: context) && !private_scope
          return { skip: true, status: :unavailable, reason: :identity_scope_unsupported }
        end

        public_scope = private_scope ? private_scope.slice(:agent_id) : {}
        key = decision_signal(context: context)&.dig(:context_key) ||
              context.dig(:prior_results, :memory_audit, :context_key) || 'global'
        traces.select! do |trace|
          scope = memory_owners(trace: trace).empty? ? public_scope : private_scope
          scope && trace_authorized?(trace: trace, scope: scope, conversation_id: context[:conversation_id],
                                     context_key: key)
        end
        pair = traces.combination(2).find { |left, right| related_traces?(left: left, right: right) }
        return { skip: true, reason: :no_related_candidates } unless pair

        scope = memory_owners(trace: pair.first).empty? ? public_scope : private_scope
        { trace_id_a: pair[0][:trace_id], trace_id_b: pair[1][:trace_id], scope: scope, context_key: key }
      end

      def related_traces?(left:, right:, **)
        left_tags = Array(left[:domain_tags]).map(&:to_s)
        right_tags = Array(right[:domain_tags]).map(&:to_s)
        owners = memory_owners(trace: left)
        shared = (left_tags & right_tags) - owners - MEMORY_METADATA_TAGS
        left[:trace_id] != right[:trace_id] && owners == memory_owners(trace: right) && !shared.empty?
      end

      def association_unavailable(runner:, traces:, scope:, **)
        if scope[:agent_id] && !(scoped_runner_api?(runner: traces, methods: [:trace]) &&
                                 scoped_runner_api?(runner: runner, methods: [:hebbian_link]))
          return { status: :unavailable, reason: :identity_scope_unsupported }
        end

        typed_link = %i[trace_id_a trace_id_b].all? do |key|
          supports_keyword?(runner: runner, method_name: :hebbian_link, keyword: key)
        end
        return if typed_link && supports_keyword?(runner: traces, method_name: :trace, keyword: :trace_id)

        { status: :unavailable, reason: :association_verification_unavailable }
      end

      def associate_memory(runner:, args:, context:, **)
        traces = context.dig(:runner_instances, :Memory_Traces)
        scope = args.fetch(:scope)
        unavailable = association_unavailable(runner: runner, traces: traces, scope: scope)
        return unavailable if unavailable

        pair = args.slice(:trace_id_a, :trace_id_b)
        fetch = lambda do |id|
          record = traces.trace(trace_id: id, **scope)
          next unless meaningful_result?(result: record)

          trace = record[:trace]
          next unless trace_authorized?(trace: trace, scope: scope, conversation_id: context[:conversation_id],
                                        context_key: args[:context_key])

          trace if trace[:trace_id] == id
        end
        return { status: :unavailable, reason: :association_candidate_unavailable } unless pair.values.all?(&fetch)

        result = runner.hebbian_link(trace_id_a: pair[:trace_id_a], trace_id_b: pair[:trace_id_b], **scope)
        return result unless meaningful_result?(result: result)

        left, right = pair.values.map(&fetch)
        return { status: :unavailable, reason: :association_verification_unavailable } unless left && right

        linked = Array(left[:associated_traces]).include?(args[:trace_id_b]) &&
                 Array(right[:associated_traces]).include?(args[:trace_id_a])
        result.merge(pair, linked: linked, coactivated: true, meaningful: true)
      end

      def compete_for_workspace(runner:, context:, **)
        # Optional workspace providers can offer read-only competitions.
        unless runner.respond_to?(:submit_for_broadcast)
          return { status: :unavailable,
                   reason: :submission_api_unavailable }
        end
        if context[:identity] && (context[:conversation_id].to_s.empty? || context[:exchange_id].to_s.empty?)
          return { status: :deferred, reason: :missing_correlation }
        end

        scope = context.slice(:identity, :conversation_id, :exchange_id)
        candidates = workspace_candidates(context: context, scope: scope)
        return { status: :skipped, reason: :no_candidates } if candidates.empty?

        # Workspace providers can keep broadcast histories. For a private turn
        # only the local caller should ever see the candidate or its owner.
        references = private_tick?(context: context) ? {} : nil
        submitted = candidates.count do |candidate|
          submit_workspace_candidate(runner: runner, candidate: candidate, references: references)[:success] == true
        end
        return { status: :skipped, reason: :no_admitted_candidates } if submitted.zero?

        workspace_winner(result: runner.run_competition, scope: scope, references: references, submitted: submitted)
      end

      def workspace_winner(result:, scope:, references:, submitted:, **)
        return result unless result[:success] == true

        winner = result.dig(:broadcast, :content)
        winner = references[winner] if references
        unless winner.is_a?(Hash) && winner[:scope] == scope
          return { status: :deferred, reason: :stale_workspace_selection }
        end

        result = { success: true, broadcast: { content: winner } } if references
        result.merge(meaningful: true, submitted: submitted)
      end

      def submit_workspace_candidate(runner:, candidate:, references:, **)
        return runner.submit_for_broadcast(**candidate) unless references

        token = SecureRandom.uuid
        response = runner.submit_for_broadcast(content: token, source: candidate[:source], domain: :general,
                                               salience: candidate[:salience])
        references[token] = candidate[:content] if response[:success] == true
        response
      end

      def workspace_candidates(context:, scope:, **)
        limit = Legion::Settings[:gaia][:tick][:workspace_candidates_per_source]
        candidates = decision_signals(context: context).first(limit).filter_map do |signal|
          next if (signal[:value] || signal[:content]).to_s.strip.empty?

          { content: { signal: signal, scope: scope }, source: :attention, domain: signal[:domain] || :general,
            salience: (signal[:attention_score] || signal[:salience] || 0.0).to_f.clamp(0.0, 1.0) }
        end
        traces = memory_traces(result: context.dig(:prior_results, :memory_retrieval))
        candidates.concat(traces.first(limit).filter_map do |trace|
          next if trace[:content_payload].to_s.strip.empty?

          { content: { trace: trace, scope: scope }, source: :memory,
            domain: Array(trace[:domain_tags]).find { |tag| !tag.to_s.start_with?('partner:', 'owner:') } || :general,
            salience: trace[:strength].to_f.clamp(0.0, 1.0) }
        end)
      end

      def demonstrated_capabilities(results:, **)
        normalize_prior_results(results: results).transform_values do |result|
          { status: phase_status(result: result), ready: meaningful_result?(result: result) }
        end
      end

      def phase_handler_context(state:, signals:, normalized_results:, prior_results:, context:, **)
        {
          state: state,
          signals: signals,
          prior_results: normalized_results,
          raw_prior_results: prior_results,
          current_signal: signals&.last,
          valences: collect_valences(prior_results: normalized_results)
        }.merge(context)
      end

      def skipped_phase_result(args:, **)
        return unless args.is_a?(Hash) && args[:skip]

        reason = args[:reason] || args[:skipped] || :phase_wiring_skip
        { status: args[:status] || :skipped, meaningful: false, reason: reason }
      end

      def discover_available_extensions(**)
        available = {}

        PHASE_MAP.each_value do |value|
          next if value.nil?

          mappings_for(value: value).each do |mapping|
            key = :"#{mapping[:ext]}_#{mapping[:runner]}"
            next if available.key?(key)

            runner_class = resolve_runner_class(ext_sym: mapping[:ext], runner_sym: mapping[:runner])
            available[key] = { ext: mapping[:ext], runner: mapping[:runner], loaded: !runner_class.nil? }
          end
        end

        available
      end

      def build_promotion_content(prior_results:, **)
        parts = [
          extract_association(assoc: prior_results[:association_walk]),
          extract_conflicts(conflicts: prior_results[:contradiction_resolution]),
          extract_reflection(reflection: prior_results[:dream_reflection]),
          extract_agenda(agenda: prior_results[:agenda_formation])
        ].compact

        return nil if parts.empty?

        "Dream cycle synthesis: #{parts.join('. ')}"
      end

      def bond_state_from(ctx:, **)
        return {} unless ctx[:identity]

        prior = ctx.dig(:prior_results, :partner_reflection)
        bond_state = prior.is_a?(Array) ? (prior.find { |item| item.is_a?(Hash) } || {}) : (prior || {})
        return bond_state if meaningful_result?(result: bond_state)

        live_partner_reflection(ctx: ctx)
      end

      def live_partner_reflection(ctx:, **)
        return {} unless ctx[:identity]

        runners = ctx[:runner_instances]
        runners ||= Legion::Gaia.registry&.runner_instances_for(identity: ctx[:identity])
        runner = runners&.dig(:Social_Attachment)
        return {} unless supports_keyword?(runner: runner, method_name: :reflect_on_bonds, keyword: :identity)

        result = runner.reflect_on_bonds(tick_results: private_metrics(context: ctx), bond_summary: {},
                                         identity: ctx[:identity])
        result.is_a?(Hash) ? result : {}
      rescue FrozenError
        raise
      rescue RuntimeError, *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.phase_wiring.live_partner_reflection')
        {}
      end

      def extract_association(assoc:, **)
        return unless assoc.is_a?(Hash) && assoc[:linked]

        "Association: linked trace #{assoc[:trace_id_a]} to #{assoc[:trace_id_b]}"
      end

      def extract_conflicts(conflicts:, **)
        return unless conflicts.is_a?(Hash) && conflicts[:resolved].to_i.positive?

        "Resolved #{conflicts[:resolved]} contradiction(s)"
      end

      def extract_reflection(reflection:, **)
        return unless reflection.is_a?(Hash) && meaningful_result?(result: reflection)

        content = reflection[:insight] || reflection[:reflection]
        return unless content.is_a?(String) && !content.empty?

        limit = Legion::Settings[:gaia][:knowledge][:promotion_reflection_length]
        "Insight: #{content[0, limit]}" if limit.positive?
      end

      def extract_agenda(agenda:, **)
        return unless agenda.is_a?(Hash) && agenda[:agenda].is_a?(Array) && agenda[:agenda].any?

        limit = Legion::Settings[:gaia][:knowledge][:promotion_agenda_limit]
        items = agenda[:agenda].first(limit).map { |a| a.is_a?(Hash) ? (a[:question] || a[:topic]) : a.to_s }
        "Agenda: #{items.compact.join('; ')}" if items.compact.any?
      end

      def collect_valences(prior_results:, **)
        return [] unless prior_results.is_a?(Hash)

        valence_result = prior_results[:emotional_evaluation]
        return [] unless valence_result.is_a?(Hash) && valence_result[:valence]

        [valence_result[:valence]]
      end

      # Custom state objects can expose observations directly instead of a hash.
      def partner_observations_from(ctx:, **)
        observations = ctx[:partner_observations]
        unless observations.is_a?(Array)
          state = ctx[:state]
          observations = state[:partner_observations] if state.is_a?(Hash)
          observations = state.partner_observations if state.respond_to?(:partner_observations)
        end
        observations = Array(observations)
        return [] unless ctx[:identity]

        observations.select do |observation|
          next false unless observation.is_a?(Hash) && observation[:identity].to_s == ctx[:identity].to_s
          next false if ctx[:conversation_id] && observation[:conversation_id].to_s != ctx[:conversation_id].to_s

          !ctx[:exchange_id] || observation[:observed_exchange_id].to_s == ctx[:exchange_id].to_s
        end
      end
    end
  end
end
