# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'singleton'
require 'legion/logging/helper'
require 'legion/gaia/phase_wiring'
require 'legion/gaia/registry_idle'
require 'legion/gaia/registry_probe'
require 'legion/gaia/registry_actions'
require 'legion/gaia/registry_tick_results'
require 'legion/gaia/registry_curiosity'
require 'legion/gaia/runner_host'
require 'legion/gaia/tracker_persistence'

module Legion
  module Gaia
    # Outcome behavior shares Registry's scoped state and mutex; it owns no state.
    module RegistryOutcomes
      include Legion::Logging::Helper
      include Legion::Gaia::RegistryActions

      GRADES = { 'correct' => :correct, 'incorrect' => :incorrect, 'completed' => :completed }.freeze

      # Only a producer with a verified outcome and the original exchange/ID can
      # close a prediction or intention. Forming an intention never calls this.
      def record_outcome(identity:, exchange_id:, outcome:, prediction_id: nil, intention_id: nil, actual: nil,
                         conversation_id: nil, context_key: nil, verified: false, **scope)
        return { status: :unavailable, reason: :unverified_outcome } unless verified == true && identity && exchange_id
        return { status: :skipped, reason: :missing_outcome_id } unless prediction_id || intention_id
        return { status: :unavailable, reason: :ambiguous_outcome_id } if prediction_id && intention_id
        unless actual.is_a?(Hash) && actual[:source] == :human_confirmation &&
               Legion::Gaia::PhaseWiring.comparable_outcome?(value: actual[:observed_outcome])
          return { status: :unavailable, reason: :outcome_evidence_required }
        end

        outcome = GRADES[outcome.to_s]
        correlation = { agent_id: Legion::Gaia.agent_id, exchange_id: exchange_id,
                        conversation_id: conversation_id, context_key: context_key || 'global',
                        generation: scope[:generation] }
        runners = runner_instances_for(identity: identity)
        @mutex.synchronize do
          results = {}
          if prediction_id
            results[:prediction] = resolve_outcome(kind: :prediction, id: prediction_id, identity: identity,
                                                   correlation: correlation, outcome: outcome, actual: actual,
                                                   runner: runners[:Prediction_Prediction])
          end
          if intention_id
            results[:intention] = resolve_outcome(kind: :intention, id: intention_id, identity: identity,
                                                  correlation: correlation, outcome: outcome, actual: actual,
                                                  runner: runners[:Volition_Volition])
          end
          results
        end
      end

      private

      def record_phase_capability!(capabilities:, phase:, data:, now:, **)
        return unless data.is_a?(Hash)

        meaningful = Legion::Gaia::PhaseWiring.meaningful_result?(result: data)
        capabilities[phase] = (capabilities[phase] || {}).merge(
          status: Legion::Gaia::PhaseWiring.phase_status(result: data), meaningful: meaningful,
          reason: data[:reason], last_observed_at: now
        )
        return unless meaningful

        outcome = data.slice(:prediction_id, :outcome, :count, :linked, :submitted, :cognitive_health,
                             :reflections_generated, :spotlight, :peripheral, :background, :dropped,
                             :curiosity_intensity, :valence, :arousal, :dominant_drive, :active_intentions)
        if phase == :identity_entropy_check
          outcome.merge!(data.slice(:entropy, :classification, :observation_count, :maturity, :trend))
        end
        outcome[:filtered_count] = data[:filtered].size if data[:filtered].is_a?(Array)
        outcome[:cognitive_health] = data[:cognitive][:health] if data[:cognitive].is_a?(Hash)
        if data[:demonstrated_capabilities].is_a?(Hash)
          outcome[:assessments] = data[:demonstrated_capabilities].transform_values do |assessment|
            assessment.slice(:status, :ready)
          end
        end
        capabilities[phase][:last_meaningful_outcome] = outcome
        capabilities[phase][:last_meaningful_at] = now
      end

      def remember_outcomes(results:, identity:, conversation_id:, exchange_id:, generation: nil,
                            submitted_exchange_id: nil, **)
        return unless identity && exchange_id

        limit = Legion::Settings[:gaia][:tick][:pending_outcome_limit]
        pending = (@pending_outcomes[identity] ||= {})
        correlation = { agent_id: Legion::Gaia.agent_id, exchange_id: submitted_exchange_id || exchange_id,
                        observed_exchange_id: exchange_id, conversation_id: conversation_id, generation: generation }
        remember_prediction(pending: pending, prediction: results[:prediction_engine], correlation: correlation)
        remember_intentions(pending: pending, actions: results[:action_selection], correlation: correlation)
        (pending.size - limit).times { pending.shift }
      end

      def remember_prediction(pending:, prediction:, correlation:, **)
        return unless Legion::Gaia::PhaseWiring.meaningful_result?(result: prediction) && prediction[:prediction_id]

        if prediction[:outcome_verifiable] == true
          claim = Legion::Gaia::PhaseWiring.prediction_claim(request: prediction[:prediction_claim])
        end
        pending[[:prediction, prediction[:prediction_id]]] ||= correlation.merge(
          claim: claim, context_key: prediction[:context_key] || 'global'
        )
      end

      def remember_intentions(pending:, actions:, correlation:, **)
        return unless Legion::Gaia::PhaseWiring.meaningful_result?(result: actions)

        Array(actions[:new_intentions]).each do |intention|
          next unless intention.is_a?(Hash) && intention[:intention_id]
          next unless intention[:goal].is_a?(String) && !intention[:goal].strip.empty?

          pending[[:intention, intention[:intention_id]]] ||= correlation.merge(
            goal: intention[:goal], context_key: actions[:context_key] || 'global'
          )
        end
      end

      def resolve_outcome(kind:, id:, identity:, correlation:, outcome:, actual:, runner:, **)
        record = @pending_outcomes.dig(identity, [kind, id])
        unless record && record.slice(*correlation.keys) == correlation
          return { status: :unavailable, reason: :unmatched_outcome }
        end
        return { status: :skipped, reason: :already_resolved } if record[:resolved]

        if kind == :prediction
          return resolve_prediction_outcome(runner: runner, record: record, id: id, identity: identity,
                                            outcome: outcome, value: actual[:observed_outcome])
        end
        return { status: :unavailable, reason: :not_completed } unless outcome == :completed
        return { status: :unavailable, reason: :missing_handler } unless runner
        if record[:generation] && !pending_intention(live_intentions(runner)[id])
          return { status: :unavailable, reason: :expired }
        end

        result = runner.complete_intention(intention_id: id)
        record[:resolved] = result[:status] == :completed
        result.merge(evidence_source: :human_confirmation, observed_outcome: actual[:observed_outcome],
                     goal: record[:goal])
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.registry.record_outcome', kind: kind)
        { status: :failed, error: e.class.name }
      end

      def resolve_prediction_outcome(runner:, record:, id:, identity:, outcome:, value:, **)
        return { status: :unavailable, reason: :unverifiable_prediction } unless record[:claim]
        return { status: :unavailable, reason: :unsupported_outcome } unless %i[correct incorrect].include?(outcome)

        scope = Legion::Gaia::PhaseWiring.private_runner_scope(identity: identity)
        unless scope && Legion::Gaia::PhaseWiring.scoped_runner_api?(runner: runner, methods: [:resolve_prediction])
          return { status: :unavailable, reason: :identity_scope_unsupported }
        end

        observed = Legion::Gaia::PhaseWiring.prediction_value(value: value, exchange_id: record[:observed_exchange_id])
        matches = record[:claim][:expected_outcome] == observed
        return { status: :unavailable, reason: :outcome_comparison_mismatch } if (outcome == :correct) != matches

        result = runner.resolve_prediction(prediction_id: id, outcome: outcome, actual: observed,
                                           identity: scope[:identity], agent_id: scope[:agent_id])
        record[:resolved] = result[:resolved] == true
        result.merge(evidence_source: :human_confirmation, observed_outcome: observed, prediction_claim: record[:claim])
      end

      def erase_predictions!(identity:, runner:, **)
        return { not_applicable: true } unless runner

        agent_id = Legion::Gaia.agent_id
        unless Legion::Gaia::Mind::Store.valid_id?(value: agent_id) &&
               Legion::Gaia::PhaseWiring.scoped_runner_api?(runner: runner, methods: [:erase_partner!])
          return { erased: false, reason: :identity_scope_unsupported }
        end

        receipt = runner.erase_partner!(identity: identity, agent_id: agent_id)
        return receipt if receipt.is_a?(Hash) && receipt[:erased] == true

        { erased: false, reason: :erasure_not_acknowledged }
      end
    end

    class Registry
      include Singleton
      include Legion::Logging::Helper
      include Legion::Gaia::RegistryOutcomes
      include Legion::Gaia::RegistryIdle
      include Legion::Gaia::RegistryProbe
      include Legion::Gaia::RegistryTickResults
      include Legion::Gaia::RegistryCuriosity

      attr_reader :runner_instances, :phase_handlers, :discovery

      def initialize
        reset!
      end

      def reset!(**)
        @scopes&.each_value do |scope|
          scope.dig(:phase_state, :reflections)&.clear!
          scope.dig(:phase_state, :curiosity)&.clear
        end
        @phase_state&.dig(:reflections)&.clear!
        @runner_instances = {}
        @phase_handlers = {}
        @phase_state = { signals: {} }
        @discovery = {}
        @scopes = {}
        @idle_contexts = {}
        @capabilities = {}
        @pending_outcomes = {}
        @tick_results = Concurrent::AtomicReference.new({}.freeze)
        @discovered = false
        @mutex = Mutex.new
      end

      def discover(**)
        @mutex.synchronize do
          previous = @runner_instances[:Attention_Attention]
          @runner_instances = build_runner_instances(existing: @runner_instances)
          # A replacement provider has not demonstrated its own sensory phase.
          unless previous.equal?(@runner_instances[:Attention_Attention])
            @capabilities[nil]&.delete(:sensory_processing)
          end
          @phase_handlers = Legion::Gaia::PhaseWiring.build_phase_handlers(
            runner_instances: @runner_instances, phase_state: @phase_state
          )
          @scopes.each do |identity, scope|
            scope[:runners] = build_runner_instances(existing: scope[:runners], identity: identity)
            scope[:handlers] = Legion::Gaia::PhaseWiring.build_phase_handlers(
              runner_instances: scope[:runners], identity: identity, phase_state: scope[:phase_state]
            )
          end
          @discovery = Legion::Gaia::PhaseWiring.discover_available_extensions
          @discovered = true
        end
        log.info("[gaia:registry] discovered: #{loaded_count}/#{total_count} extensions, #{wired_count} phases wired")
      end

      def rediscover(**)
        discover
        { rediscovered: true, wired_phases: wired_count, phase_list: phase_list }
      end

      def ensure_wired
        discover unless @discovered
      end

      def runner_instances_for(identity:, **)
        return @runner_instances if identity.nil?

        scope_for(identity: identity)[:runners]
      end

      # The scoped host may survive rediscovery. Its attachment methods always
      # receive the current durable subject from Mind.
      def attachment_for(identity:, **)
        runner = runner_instances_for(identity: identity)[:Social_Attachment]
        unless runner.is_a?(Legion::Gaia::RunnerHost) && runner.identity == identity &&
               runner.runner_module == Legion::Extensions::Agentic::Social::Attachment::Runners::Attachment
          raise Legion::Gaia::Mind::Store::InvalidUpdate, 'scoped attachment runner unavailable'
        end

        runner
      end

      def phase_handlers_for(identity:, **)
        return @phase_handlers if identity.nil?

        scope_for(identity: identity)[:handlers]
      end

      def supported_optional_phases(identity:, requested:, **)
        requested = Array(requested).map(&:to_sym)
        unknown = requested - Legion::Gaia::PhaseWiring::OPTIONAL_PHASES
        raise ArgumentError, "unsupported optional phases: #{unknown.join(', ')}" unless unknown.empty?

        host = tick_host_for(identity: identity)
        return [] unless Legion::Gaia::PhaseWiring.supports_keyword?(runner: host, method_name: :execute_tick,
                                                                     keyword: :enabled_optional_phases)

        requested
      end

      def capabilities_for(identity:, enabled_optional_phases: [], **)
        runners = runner_instances_for(identity: identity)
        enabled = supported_optional_phases(identity: identity, requested: enabled_optional_phases)
        observed = @mutex.synchronize { ::Marshal.load(::Marshal.dump(@capabilities[identity] || {})) }
        capabilities = Legion::Gaia::PhaseWiring::PHASE_MAP.to_h do |phase, mappings|
          # Operator-provided runners can implement only some of the mapped operations.
          loaded = Legion::Gaia::PhaseWiring.mappings_for(value: mappings).all? do |mapping|
            runners[:"#{mapping[:ext]}_#{mapping[:runner]}"].respond_to?(mapping[:fn])
          end
          loaded = !Legion::Gaia.mind.nil? if phase == :identity_entropy_check
          observation = observed[phase] || {}
          [phase, capability_state(phase: phase, loaded: loaded, observation: observation,
                                   enabled: enabled, requested: enabled_optional_phases)]
        end
        Legion::Gaia::PhaseWiring::PHASE_OWNERS.each do |phase, ownership|
          next if capabilities.key?(phase)

          capabilities[phase] = ownership.merge(ready: false, status: :inactive)
        end
        capabilities
      end

      def record_tick_result(result:, identity:, conversation_id: nil, exchange_id: nil, context_key: nil, host: nil,
                             generation: nil, submitted_exchange_id: nil, **)
        return unless result.is_a?(Hash) && result[:results].is_a?(Hash)

        results = Legion::Gaia::PhaseWiring.normalize_prior_results(results: result[:results])
        now = Time.now.utc
        snapshot = ::Marshal.load(::Marshal.dump(result))
        @mutex.synchronize do
          remember_snapshot!(snapshot:, context_key:, identity:, conversation_id:, generation:)
          remember_reflection!(result:, reflection: results[:post_tick_reflection], exchange_id:, context_key:,
                               identity:, conversation_id:, generation:)
          if result.dig(:individuality, :recorded)
            remember_idle_context!(identity: identity, context_key: context_key, host: host)
          end
          capabilities = (@capabilities[identity] ||= {})
          results.each do |phase, data|
            record_phase_capability!(capabilities: capabilities, phase: phase, data: data, now: now)
          end
          Array(result[:phases_skipped]).each do |phase|
            capabilities[phase] = (capabilities[phase] || {}).merge(
              status: :budget_skipped, meaningful: false, reason: :tick_budget_exhausted, last_observed_at: now
            )
          end
          meta = results[:metacognition]
          if Legion::Gaia::PhaseWiring.meaningful_result?(result: meta) && meta[:demonstrated_capabilities].is_a?(Hash)
            meta[:demonstrated_capabilities].each do |phase, assessment|
              capabilities[phase][:metacognition] = assessment.dup if capabilities[phase]
            end
          end
          remember_outcomes(results:, exchange_id:, submitted_exchange_id:, identity:, conversation_id:, generation:)
        end
      end

      def erase_identity!(identity:, **)
        runner = @mutex.synchronize { @scopes.dig(identity, :runners, :Prediction_Prediction) }
        prediction = erase_predictions!(identity: identity, runner: runner)
        @mutex.synchronize do
          retired = @scopes.delete(identity)
          retired&.dig(:phase_state, :reflections)&.clear!
          retired&.dig(:phase_state, :curiosity)&.clear
          @idle_contexts.delete(identity)
          @capabilities.delete(identity)
          @pending_outcomes.delete(identity)
          forget_snapshots!(identity: identity)
        end
        { erased: prediction[:erased] == true || prediction[:not_applicable] == true, identity: identity,
          prediction: prediction }
      end

      def loaded_count(**)
        @discovery.count { |_, value| value[:loaded] }
      end

      def total_count
        @discovery.size
      end

      def wired_count
        @phase_handlers.size
      end

      def phase_list
        @phase_handlers.keys
      end

      private

      def capability_state(phase:, loaded:, observation:, enabled:, requested:, **)
        optional = Legion::Gaia::PhaseWiring::OPTIONAL_PHASES.include?(phase)
        active = !optional || enabled.include?(phase)
        reason = if phase == :identity_entropy_check && !loaded
                   :mind_unavailable
                 elsif !loaded
                   :missing_handler
                 elsif !active
                   requested.include?(phase) ? :tick_opt_in_unsupported : :not_enabled
                 else
                   observation[:reason] || :not_demonstrated
                 end
        ready = loaded && active && observation[:status] == :completed && observation[:meaningful] == true
        observation.merge(loaded: loaded, ready: ready, reason: ready ? nil : reason,
                          owner: optional ? :optional_tick : :tick)
      end

      def remember_reflection!(identity:, result:, reflection:, **scope)
        return unless reflection && (identity.nil? || result.dig(:individuality, :recorded) == true)

        state = identity ? @scopes.dig(identity, :phase_state) : @phase_state
        state&.dig(:reflections)&.remember(reflection: reflection, identity: identity, **scope)
      end

      def scope_for(identity:, **)
        raise ArgumentError, 'identity must not be blank' if identity.to_s.strip.empty?

        @mutex.synchronize do
          @scopes[identity] ||= begin
            runners = build_runner_instances(existing: {}, identity: identity)
            state = { signals: {} }
            handlers = Legion::Gaia::PhaseWiring.build_phase_handlers(
              runner_instances: runners, identity: identity, phase_state: state
            )
            { runners: runners, phase_state: state, handlers: handlers }
          end
        end
      end

      def build_runner_instances(existing:, identity: nil, **)
        mappings = [{ ext: :Tick, runner: :Orchestrator }, { ext: :Social, runner: :Calibration }]
        Legion::Gaia::PhaseWiring::PHASE_MAP.each_value do |value|
          mappings.concat(Legion::Gaia::PhaseWiring.mappings_for(value: value))
        end
        mappings.each_with_object({}) do |mapping, instances|
          key = :"#{mapping[:ext]}_#{mapping[:runner]}"
          next if instances.key?(key)

          runner_class = Legion::Gaia::PhaseWiring.resolve_runner_class(ext_sym: mapping[:ext],
                                                                        runner_sym: mapping[:runner])
          next unless runner_class

          original = existing[key]
          instances[key] = if original && original.runner_module.equal?(runner_class)
                             original
                           else
                             Legion::Gaia::RunnerHost.new(runner_module: runner_class, identity: identity)
                           end
        end
      end
    end
    private_constant :RegistryOutcomes, :RegistryIdle, :RegistryProbe
  end
end
