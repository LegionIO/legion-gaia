# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'concurrent/map'
require 'digest/sha2'
require 'securerandom'
require 'legion/apollo/helpers/gaia_state'
require 'legion/extensions/agentic/affect/emotion/helpers/valence'
require 'legion/extensions/agentic/defense/epistemic_vigilance'
require 'legion/extensions/agentic/executive/volition/helpers/intention'
require 'legion/extensions/agentic/memory/trace/storage'
require 'legion/extensions/agentic/self/reflection/helpers/constants'
require 'legion/extensions/agentic/self/tick_metrics'
require 'legion/extensions/agentic/social/social'
require 'legion/extensions/agentic/social/theory_of_mind'
require 'legion/extensions/agentic/language/helpers/dream'
require 'legion/gaia/bond_registry'
require 'legion/gaia/correction'
require 'legion/gaia/dream_memory'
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
        partner_reflection: { ext: :Social, runner: :Attachment, fn: :reflect_on_bonds }.freeze,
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
          evidence = active_evidence(context: ctx)
          args = { signals: ctx[:signals] || [], active_wonders: evidence&.wonders || [] }
          if private_tick?(context: ctx)
            args[:domain_counts] = evidence ? { evidence.domain => evidence.domain_count } : {}
          end
          args
        },
        emotional_evaluation: lambda { |**ctx|
          signal = decision_signal(context: ctx)
          return { skip: true, reason: :no_attended_signal } unless signal

          args = { signal: signal, source_type: signal[:source_type] || :ambient }
          evidence = active_evidence(context: ctx, selected: signal)
          args.merge!(domain: evidence.domain, domain_count: evidence.domain_count) if evidence
          args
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

          contact = active_contact(ctx: ctx)
          evidence = contact ? Legion::Gaia.social_task_evidence(identity: ctx[:identity], **contact) : {}
          { tick_results: ctx[:prior_results] || {},
            human_observations: partner_observations_from(ctx: ctx), **evidence }
        },
        theory_of_mind: lambda { |**ctx|
          if Array(ctx[:signals]).empty? && partner_observations_from(ctx: ctx).empty?
            return { skip: true,
                     reason: :idle_no_signals }
          end

          { tick_results: ctx[:prior_results] || {},
            human_observations: partner_observations_from(ctx: ctx) }
        },
        gut_instinct: lambda { |**ctx|
          signal = decision_signal(context: ctx)
          evidence = active_evidence(context: ctx, selected: signal) if signal
          { valences: collect_valences(prior_results: ctx[:prior_results]), memory_signals: evidence&.outcomes || [] }
        },
        action_selection: lambda { |**ctx|
          { tick_results: ctx[:prior_results] || {},
            cognitive_state: executive_cognitive_state(
              prior_results: ctx[:prior_results] || {}, previous_reflection: ctx[:previous_reflection],
              signals: decision_signals(context: ctx)
            ),
            bond_state: bond_state_from(ctx: ctx), include_sources: true }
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
        partner_reflection: ->(**) { {} },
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

      # One bounded history per Registry scope. No provider text survives the
      # turn here, and a retry of the same exchange cannot feed itself.
      class ReflectionHistory
        include Legion::Logging::Helper

        def initialize(**)
          @entries = Concurrent::AtomicReference.new({}.freeze)
        end

        def remember(reflection:, generation:, exchange_id:, **scope)
          key = history_key(generation: generation, **scope)
          return unless key && Legion::Gaia::PhaseWiring.meaningful_result?(result: reflection)

          summary = Legion::Gaia::PhaseWiring.extract_reflection_state(reflection: reflection)
          return if summary.empty?

          record = [generation&.dup&.freeze, exchange_id&.dup&.freeze, summary.freeze].freeze
          limit = Legion::Settings[:gaia][:tick][:signal_history_capacity]
          overflow = 0
          @entries.update do |rows|
            updated = rows.except(key)
            updated[key] = record
            overflow = updated.size - limit
            overflow.times { updated.shift }
            updated.freeze
          end
          overflow
        end

        def previous(generation:, exchange_id:, **scope)
          key = history_key(generation: generation, **scope)
          return {} unless key

          limit = Legion::Settings[:gaia][:tick][:signal_history_capacity]
          rows = @entries.get
          if rows.size > limit
            rows = @entries.update do |current|
              next current if current.size <= limit

              updated = current.dup
              (updated.size - limit).times { updated.shift }
              updated.freeze
            end
          end
          epoch, exchange, summary = rows[key]
          return {} if epoch != generation || (exchange && exchange == exchange_id)

          summary || {}
        end

        def clear!(**)
          @entries.set({}.freeze)
        end

        private

        def history_key(identity:, conversation_id:, context_key:, generation:, **)
          if identity
            return unless Legion::Gaia::PhaseWiring.private_runner_scope(identity: identity)
            return unless Legion::Gaia::PhaseWiring.scoped_digest?(value: generation)
            return unless context_key == 'global' || Legion::Gaia::PhaseWiring.scoped_digest?(value: context_key)
          end

          [Legion::Gaia.agent_id, identity, context_key, conversation_id].map { |item| item&.dup&.freeze }.freeze
        end
      end

      module_function

      # The public dream reads only completed phase summaries. An idle personal
      # dream starts from a fresh Mind projection and never passes phase payloads,
      # retained sensory input or bond data to a provider.
      def dream_arguments(context:, phase:, **)
        prior = context[:prior_results] || {}
        dream = context[:dream]
        if private_tick?(context: context)
          return private_dream_arguments(context: context, prior: prior, dream: dream, phase: phase)
        end

        public_dream_arguments(context: context, prior: prior, phase: phase)
      end

      def private_dream_arguments(context:, prior:, dream:, phase:, **)
        return { skip: true, reason: :private_generation } unless scoped_dream?(context: context)
        return { skip: true, reason: :unchanged_evidence } if dream[:unchanged]

        results = dream_selection(reflection: prior[:dream_reflection])
        evidence = dream[:evidence]
        inquiry = evidence[:hypotheses].first if dream[:inquiry] && evidence[:hypotheses]&.one?
        project_dream_arguments(results: results, evidence: evidence, dream: dream, phase: phase,
                                identity: context[:identity], source_occurrences: dream[:source_occurrences],
                                inquiry: inquiry)
      end
      private_class_method :private_dream_arguments

      def public_dream_arguments(context:, prior:, phase:, **)
        results = prior.slice(:agenda_formation, :contradiction_resolution, :dream_reflection)
        summaries = memory_traces(result: prior[:memory_audit]).filter_map do |trace|
          payload = trace[:content_payload]
          payload[:summary] if payload.is_a?(Hash)
        end
        project_dream_arguments(results: results, evidence: { memories: summaries }, dream: nil, phase: phase,
                                identity: context[:identity], source_occurrences: nil, inquiry: nil)
      end
      private_class_method :public_dream_arguments

      def project_dream_arguments(results:, evidence:, dream:, phase:, identity:, source_occurrences:, inquiry:, **)
        packed = Legion::Extensions::Agentic::Language::Helpers::Dream.project(
          tick_results: results, evidence: evidence, source_occurrences: source_occurrences, include_sources: true
        )
        current = packed[:current]
        sources = packed[:source_occurrences]
        if dream&.key?(:packed_source_occurrences) && dream[:packed_source_occurrences] != sources
          return { skip: true, reason: :source_changed }
        end
        return { skip: true, reason: :no_dream_content } if current.empty?

        if phase == :dream_reflection
          projection = { evidence: current }
          projection[:source_occurrences] = sources if source_occurrences
          return { dream_results: projection, enhance: identity.nil? }
        end

        state = { source: :dream, evidence: current }
        state[:inquiry] = inquiry if inquiry
        selected = selected_dream_occurrence(results: results, current: current, sources: sources)
        state[:selected_occurrence] = selected if selected
        arguments = { tick_results: results.slice(:dream_reflection), cognitive_state: state,
                      dream_scope: dream&.dig(:scope) }
        arguments[:source_occurrences] = sources if source_occurrences
        arguments
      end
      private_class_method :project_dream_arguments

      def selected_dream_occurrence(results:, current:, sources:, **)
        selection = results.dig(:dream_reflection, :proposal)
        return unless selection

        field, index = selection.values_at(:field, :index)
        text = current[field]&.[](index)
        sources.find { |row| row.values_at(:field, :text) == [field, text] } if text
      end
      private_class_method :selected_dream_occurrence

      def scoped_dream?(context:, **)
        dream = context[:dream]
        dream && context[:identity] && context[:identity] == dream[:identity] && dream[:scope] &&
          Array(context[:signals]).empty? && Array(context[:partner_observations]).empty?
      end
      private_class_method :scoped_dream?

      # Self may nominate an item already in this review. Never forward its
      # text. Language rechecks the position against its final packed input.
      def dream_selection(reflection:, **)
        return {} unless meaningful_result?(result: reflection) && reflection[:source] == :mechanical
        return {} if reflection.values_at(:withdrawn, :revoked, :stale, :invalidated, :skip, :skipped).any?

        proposal = reflection[:proposal]
        return {} unless proposal.is_a?(Hash) && proposal.size == 2

        field, index = proposal.values_at(:field, :index)
        return {} unless %i[questions next_checks].include?(field) && index.is_a?(Integer) && index >= 0

        { dream_reflection: { source: :mechanical, proposal: { field: field, index: index } } }
      end
      private_class_method :dream_selection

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

        layers = [input, input[:metadata], input[:context]].grep(Hash)
        layers << input[:metadata][:context] if input[:metadata].is_a?(Hash) && input[:metadata][:context].is_a?(Hash)
        layers.any? do |layer|
          domains = Array(layer[:domain]) + Array(layer[:domain_tags])
          next true if Legion::Apollo::Helpers::GaiaState.reserved_tags?(tags: domains)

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
        results = (context[:prior_results] || {}).except(:elapsed, :budget, :previous_cognitive_health)
        results.merge!(context.slice(:elapsed, :budget))
        previous = context.dig(:previous_reflection, :health)
        if Legion::Extensions::Agentic::Self::SnapshotFields.unit?(value: previous)
          results[:previous_cognitive_health] = previous
        end
        prediction = results.delete(:prediction_engine)
        # Older regulators use confidence when accuracy is absent. Leave this
        # setpoint unobserved until we have real outcomes for the current domain.
        if meaningful_result?(result: prediction) && measured_accuracy?(measurement: prediction)
          results[:prediction_engine] = prediction.slice(:accuracy, :total_outcomes)
        end

        receipt = maintenance_measurement(context: context, phase: results[:memory_consolidation])
        results[:memory_consolidation] = receipt if receipt
        results
      end

      # The background actor owns decay. Accept its most recent completed
      # measurement once, only for this boot's public store.
      def maintenance_measurement(context:, phase:, **)
        state = context[:maintenance_state]
        return unless state && phase.is_a?(Hash) && phase[:status] == :deferred
        return unless phase[:reason] == :background_decay_actor
        return if private_tick?(context: context)

        boot = Legion::Gaia.memory_snapshot_scope
        return unless boot && boot[:generation]

        agent = boot[:agent_id]
        return unless Legion::Gaia::Mind::Store.valid_id?(value: agent)

        summary = Legion::Extensions::Agentic::Memory::Trace.last_maintenance_summary(
          agent_id: agent, generation: boot[:generation]
        )
        return unless summary && summary[:maintained_at].is_a?(Time)
        return if state[:agent_id] == agent && state[:maintained_at] && state[:maintained_at] >= summary[:maintained_at]

        state.replace(agent_id: agent, maintained_at: summary[:maintained_at])
        summary.slice(:total, :pruned)
      end
      private_class_method :maintenance_measurement

      def scoped_digest?(value:, **)
        value.is_a?(String) && value.ascii_only? && value.match?(/\A[0-9a-f]{64}\z/)
      end

      def active_evidence(context:, selected: nil, **)
        evidence = context[:attention_evidence]
        return unless evidence.is_a?(Legion::Gaia::Mind::Attention::Evidence)

        observations = partner_observations_from(ctx: context)
        return unless observations.one? && observations.first[:event_id] == evidence.event_id
        return unless observations.first[:generation] == evidence.generation
        return unless observations.first[:context_key] == evidence.context_key
        return evidence unless selected

        return unless Array(context[:signals]).one?
        return unless selected[:source_type] == :human_direct && selected[:domain] == evidence.domain
        return unless selected[:context_key] == evidence.context_key && !selected[:signal_only] && !selected[:private]

        keys = %i[identity conversation_id exchange_id]
        evidence if selected.values_at(*keys) == context.values_at(*keys)
      end

      def reflection_generation(context:, signals:, **)
        return unless signals.one?

        first = signals.first
        return unless first && first[:source_type] == :human_direct && !first[:private] && !first[:signal_only]
        return if context[:conversation_id].to_s.empty? || context[:exchange_id].to_s.empty?

        keys = %i[identity conversation_id exchange_id]
        return unless first.values_at(*keys) == context.values_at(*keys)
        return if first[:principal_id] && first[:principal_id] != context[:identity]

        observations = partner_observations_from(ctx: context).select do |item|
          item[:context_key] == first[:context_key] && scoped_digest?(value: item[:event_id])
        end
        observations.first[:generation] if observations.one?
      end

      def build_cognitive_state(prior_results:, previous_reflection: nil, signals: [], **)
        raise ArgumentError, 'prior_results is required' if prior_results.nil?

        state = {
          curiosity: extract_curiosity_state(prior_results: prior_results),
          reflection: previous_reflection&.dup || {},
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

        state[:curiosity].delete(:source)
        state[:curiosity].merge!(
          top_question: signal[:value] || signal[:content],
          top_domain: signal[:domain] || Array(signal[:tags]).first || :general
        )
        score = signal[:attention_score] || signal[:salience]
        state[:emotion][:arousal] = [state[:emotion][:arousal], score.to_f.clamp(0.0, 1.0)].max if score
      end

      def apply_memory_influence!(state:, traces:, selected_trace:, **)
        if selected_trace.is_a?(Hash)
          payload = Legion::Gaia::Correction.screened(payload: selected_trace[:content_payload], stored: true)
          content = payload.is_a?(Hash) ? payload.fetch(:corrected_constraint, payload[:content]) : payload
          if content.is_a?(String)
            state[:curiosity].delete(:source)
            state[:curiosity][:top_question] = content
            state[:curiosity][:top_domain] =
              memory_domains(signals: [{ tags: selected_trace[:domain_tags] }]).first || :general
          end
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
        wonder = Array(wmi[:top_wonders]).first
        state = {
          intensity: wmi[:curiosity_intensity] || 0.0,
          active_count: wmi[:active_count] || 0,
          top_question: wmi.dig(:top_wonders, 0, :question),
          top_domain: wonder.is_a?(Hash) ? wonder.fetch(:domain, :general) : :general
        }
        projection = Legion::Gaia::Mind::RetainedQuestion.project(wonder: wonder)
        state[:source] = projection[:source] if projection
        state
      end

      def executive_cognitive_state(prior_results:, **)
        state = build_cognitive_state(prior_results: prior_results, **)
        source = state.dig(:curiosity, :source)
        unless Legion::Extensions::Agentic::Executive::Volition::Helpers::Intention.valid_source?(source: source)
          state[:curiosity].delete(:source)
        end
        state
      end

      def extract_reflection_state(reflection:, **)
        health = reflection[:cognitive_health]
        pending = reflection[:reflections_generated]
        return {} unless Legion::Extensions::Agentic::Self::SnapshotFields.unit?(value: health)
        return {} unless pending.is_a?(Integer) && pending >= 0

        state = { health: health, pending_adaptations: pending }
        entries = reflection[:new_reflections]
        severity = entries.last[:severity] if entries.is_a?(Array) && entries.last.is_a?(Hash)
        allowed = Legion::Extensions::Agentic::Self::Reflection::Helpers::Constants::SEVERITIES
        state[:recent_severity] = severity if pending.positive? && allowed.include?(severity)
        state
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
        arousal = gut[:arousal] if gut[:reliable] == true && meaningful_result?(result: gut)
        { arousal: arousal || 0.0 }
      end

      # Discovery accepts operator-installed runners, including domains which
      # may be added or removed between calls to Registry#rediscover.
      def resolve_runner_class(ext_sym:, runner_sym:, **)
        raise ArgumentError, 'extension and runner are required' if ext_sym.nil? || runner_sym.nil?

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
        raise ArgumentError, 'runner_instances is required' if runner_instances.nil?

        phase_state[:reflections] ||= Legion::Gaia::PhaseWiring::ReflectionHistory.new
        phase_state[:curiosity] ||= Concurrent::Map.new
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

            context = context.merge(identity: identity || context[:identity], runner_instances: runner_instances,
                                    curiosity_receivers: phase_state[:curiosity])
            apply_phase_history!(context: context, signals: signals, phase: phase, phase_state: phase_state)
            if phase == :memory_audit && !context[:context_key] && Array(signals).empty?
              trim_signal_history!(history: phase_state[:signals])
              signals = phase_state[:signals][context[:conversation_id]] || []
            end
            result = execute_phase_handler(
              active: active, arg_builder: PHASE_ARGS[phase], phase: phase, state: state,
              signals: signals, prior_results: prior_results, context: context
            )
            save_phase_history!(context: context, phase: phase, result: result, phase_state: phase_state)
            result
          end
        }
      end

      def apply_phase_history!(context:, signals:, phase:, phase_state:, **)
        return unless %i[action_selection homeostasis_regulation].include?(phase)

        context[:previous_reflection] = phase_state[:reflections]&.previous(
          identity: context[:identity], conversation_id: context[:conversation_id], exchange_id: context[:exchange_id],
          context_key: signals.first&.dig(:context_key),
          generation: reflection_generation(context: context, signals: signals)
        )
        return unless phase == :homeostasis_regulation

        context.delete(:maintenance_state)
        context[:maintenance_state] = phase_state.fetch(:maintenance, {}).dup unless context[:identity]
      end
      private_class_method :apply_phase_history!

      def save_phase_history!(context:, phase:, result:, phase_state:, **)
        return unless %i[homeostasis_regulation sensory_processing].include?(phase)
        return unless meaningful_result?(result: result)

        if phase == :homeostasis_regulation
          return if context[:identity] || !result[:signals].is_a?(Hash) || !result[:signals][:memory_health]

          phase_state[:maintenance] = context[:maintenance_state]
        elsif result[:filtered].is_a?(Array)
          history = phase_state[:signals]
          history.delete(context[:conversation_id])
          history[context[:conversation_id]] = result[:filtered]
          trim_signal_history!(history: history)
        end
      end
      private_class_method :save_phase_history!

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
        if skipped_result
          log.debug do
            "action=phase phase=#{phase} status=#{skipped_result[:status]} reason=#{skipped_result[:reason]}"
          end
          return skipped_result
        end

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
        report = annotate_phase_result(result: result, status: phase_status(result: result), started_at: started_at)
        log.debug do
          "action=phase phase=#{phase} provider=#{report[:provider]} status=#{report[:status]} " \
            "meaningful=#{report[:meaningful]} reason=#{report[:reason]} duration_ms=#{report[:elapsed_ms]}"
        end
        report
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

      # The durable model belongs to the committed Mind scope. Temporary
      # provider stores must not carry a different project's state.
      def phase_receiver(phase:, runner:, context:, **)
        if %i[working_memory_integration agenda_formation].include?(phase) &&
           runner.is_a?(Legion::Gaia::RunnerHost) && private_tick?(context: context)
          return curiosity_receiver(runner: runner, context: context)
        end
        return runner unless %i[post_tick_reflection gut_instinct working_memory_integration
                                emotional_evaluation].include?(phase)
        return runner unless runner.is_a?(Legion::Gaia::RunnerHost) && private_tick?(context: context)
        return unless runner.identity == context[:identity]

        Legion::Gaia::RunnerHost.new(runner_module: runner.runner_module, identity: runner.identity)
      end
      private_class_method :phase_receiver

      def curiosity_owner(runner:, identity:, context_key:, receivers:, generation: nil, **)
        return unless runner.is_a?(Legion::Gaia::RunnerHost) && receivers.is_a?(Concurrent::Map)

        context = { identity: identity, context_key: context_key, curiosity_receivers: receivers }
        scope = curiosity_scope(context: context)
        return unless scope && (!generation || scope[:generation] == generation)

        curiosity_receiver(runner: runner, context: context)
      end

      # The native wonder lifecycle stays on one receiver. Registry already
      # owns these in-process phase receivers and clears them on withdrawal.
      def curiosity_receiver(runner:, context:, **)
        return unless runner.identity == context[:identity]

        receivers = context[:curiosity_receivers]
        scope = curiosity_scope(context: context)
        limit = Legion::Gaia::Settings::MIND_PROJECT_LIMIT + 1
        unless receivers && scope
          return Legion::Gaia::RunnerHost.new(runner_module: runner.runner_module, identity: runner.identity)
        end

        key = scope[:key]
        current = receivers[key]
        if current &&
           (current[:generation] != scope[:generation] || current[:runner].runner_module != runner.runner_module)
          receivers.delete_pair(key, current)
          current = nil
        end
        unless current
          candidate = { generation: scope[:generation],
                        runner: Legion::Gaia::RunnerHost.new(runner_module: runner.runner_module,
                                                             identity: runner.identity) }.freeze
          current = receivers.compute_if_absent(key) { candidate }
        end
        receivers.each_pair do |other, value|
          break if receivers.size <= limit

          receivers.delete_pair(other, value) unless other == key
        end
        current[:runner]
      end
      private_class_method :curiosity_receiver

      def curiosity_scope(context:, **)
        scope = private_runner_scope(identity: context[:identity])
        return unless scope

        project = context[:context_key] || decision_signal(context: context)&.dig(:context_key)
        return unless project == 'global' || scoped_digest?(value: project)

        generation = Legion::Gaia.partner_scope(identity: context[:identity])
        return unless scoped_digest?(value: generation)

        key = [scope[:agent_id], scope[:identity], project].map { |value| value.dup.freeze }.freeze
        { key: key, generation: generation.dup.freeze }.freeze
      end
      private_class_method :curiosity_scope

      def invoke_phase_runner(phase:, handler:, args:, context:, **)
        return { status: :unavailable, reason: :missing_handler } unless handler[:instance]

        runner = phase_receiver(phase: phase, runner: handler[:instance], context: context)
        return { status: :unavailable, reason: :identity_mismatch } unless runner

        unavailable = runner_unavailability(runner: runner, method_name: handler[:fn], args: args, context: context)
        return unavailable if unavailable

        case phase
        when :partner_reflection
          return { status: :unavailable, reason: :identity_scope_unsupported } unless supports_keyword?(
            runner: runner, method_name: handler[:fn], keyword: :subject
          )

          scoped_attachment(ctx: context, for_action: false)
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
          if context[:dream][:defer]
            context[:dream][:defer].call(selection: args[:tick_results])
            return { status: :deferred, reason: :pending_journal }
          end

          prior = context[:dream].fetch(:prior_fingerprints, {})
          narrations = context[:dream].fetch(:prior_narrations, [])
          return runner.narrate(
            **args, identity: context[:identity], prior_fingerprints: prior, prior_narrations: narrations
          ) { |record| context[:dream][:record] = record }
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

        empty = memory[:status] == :skipped && memory[:reason] == :no_candidates &&
                memory[:traces] == [] && !memory[:error] && memory[:success] != false
        if meaningful_result?(result: memory) || empty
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

        payload = Legion::Gaia::Correction.screened(payload: trace[:content_payload], stored: true)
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

      def personal_audit?(context:, **)
        context[:identity] && context[:context_key] && Array(context[:signals]).empty?
      end
      private_class_method :personal_audit?

      def retrieve_relevant_memory(runner:, context:, audit:, **)
        unless supports_keyword?(runner: runner, method_name: :retrieve_by_domain, keyword: :domain_tag) &&
               supports_keyword?(runner: runner, method_name: :retrieve_ranked, keyword: :trace_ids)
          return { status: :unavailable, reason: :authorized_candidate_api_unavailable }
        end

        if audit && personal_audit?(context: context)
          return { status: :skipped, reason: :no_relevant_query } unless scoped_dream?(context: context)

          return Legion::Gaia::DreamMemory.audit(runner: runner, identity: context[:identity],
                                                 context_key: context[:context_key], cue: context[:dream][:memory_cue])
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
        if context[:dream] && context.dig(:prior_results, :memory_audit, :related)
          return { skip: true, reason: :existing_evidence }
        end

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
        if references && runner.is_a?(Legion::Gaia::RunnerHost)
          return { status: :unavailable, reason: :identity_mismatch } unless runner.identity == context[:identity]

          # The provider retains and boosts losers. Private references are only
          # resolvable for this call, so their competition has the same lifetime.
          runner = Legion::Gaia::RunnerHost.new(runner_module: runner.runner_module, identity: runner.identity)
        end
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
          current_signal: signals&.last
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
        # Never treat an earlier result or the strongest cached bond as the
        # authority for an action. Recheck the same scope at the point of use.
        scoped_attachment(ctx: ctx, for_action: true)
      end

      def scoped_attachment(ctx:, for_action:, **)
        identity = ctx[:identity]
        return { status: :unavailable, reason: :authenticated_identity_required } unless identity

        contact = ctx[:dream] ? dream_contact(ctx: ctx) : active_contact(ctx: ctx)
        return { status: :skipped, reason: :no_scoped_contact } unless contact

        Legion::Gaia.attachment_reflection(identity: identity, for_action: for_action, **contact)
      end

      def dream_contact(ctx:, **)
        return unless ctx.dig(:dream, :identity) == ctx[:identity] && ctx.dig(:dream, :scope)
        return unless Array(ctx[:signals]).empty? && ctx[:context_key]

        { context_key: ctx[:context_key], dream_scope: ctx[:dream][:scope] }
      end

      def active_contact(ctx:, **)
        signal = decision_signal(context: ctx)
        return unless signal && signal[:source_type] == :human_direct && !signal[:signal_only] && !signal[:private]
        return unless ctx[:identity] && signal.values_at(:identity, :principal_id).compact.uniq == [ctx[:identity]]

        fields = %i[context_key conversation_id exchange_id]
        return unless fields.all? do |field|
          Legion::Gaia::Mind::Store.valid_id?(value: signal[field]) && (!ctx[field] || ctx[field] == signal[field])
        end

        signal.slice(*fields)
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
        return unless agenda.is_a?(Hash) && agenda[:agenda].is_a?(Array)
        return unless meaningful_result?(result: agenda)
        return unless agenda[:status].nil? || agenda[:status].to_s == 'completed'
        return if private_input?(input: agenda) || agenda[:agenda].any? { |row| private_input?(input: row) }

        limit = Legion::Settings[:gaia][:knowledge][:promotion_agenda_limit]
        items = agenda[:agenda].lazy.filter_map do |row|
          text = agenda_text(item: row, source: agenda[:source])
          next unless text.is_a?(String) && text.valid_encoding? && !text.strip.empty?

          text.strip if Legion::Extensions::Agentic::Defense::EpistemicVigilance.eligible_text?(text: text)
        end.take(limit).to_a
        "Agenda: #{items.join('; ')}" if items.any?
      end

      def agenda_text(item:, source:, **)
        return item unless item.is_a?(Hash)
        return unless item[:status].nil? || item[:status].to_s == 'completed'
        return if item[:success] == false || item[:error] || item[:meaningful] == false
        return item[:question] || item[:topic] unless item.key?(:summary) && source.to_s == 'curiosity'

        curiosity_summary(item: item)
      end
      private_class_method :agenda_text

      # The Learning runner and its JSON round trip both carry the original
      # wonder's domain. Never infer public provenance from summary text.
      def curiosity_summary(item:, **)
        return unless item[:source].to_s == 'curiosity' && item[:type].to_s == 'curious'
        return unless item[:weight].is_a?(Numeric) && item.except(:type, :source, :weight, :summary, :metadata).empty?

        metadata = item[:metadata]
        return unless metadata.is_a?(Hash) && metadata.except(:wonder_id, :domain, :gap_type).empty?
        return unless Legion::Gaia::Mind::Store.valid_id?(value: metadata[:wonder_id])
        return unless metadata.values_at(:domain, :gap_type).all? do |value|
          (value.is_a?(Symbol) || value.is_a?(String)) && value.to_s.valid_encoding? && !value.to_s.strip.empty?
        end

        return if %w[private local team].include?(metadata[:domain].to_s.strip.downcase)

        item[:summary]
      end
      private_class_method :curiosity_summary

      def collect_valences(prior_results:, **)
        return [] unless prior_results.is_a?(Hash)

        valence_result = prior_results[:emotional_evaluation]
        return [] unless meaningful_result?(result: valence_result)

        values = valence_result[:valence]
        return [] unless values.is_a?(Hash)

        dimensions = Legion::Extensions::Agentic::Affect::Emotion::Helpers::Valence::DIMENSIONS
        unless dimensions.all? { |key| Legion::Extensions::Agentic::Self::SnapshotFields.unit?(value: values[key]) }
          return []
        end

        [values.slice(*dimensions)]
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
