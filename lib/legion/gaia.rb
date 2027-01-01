# frozen_string_literal: true

require 'concurrent/atomic/atomic_boolean'
require 'concurrent/atomic/atomic_reference'
require 'concurrent/atomic/event'
require 'concurrent/map'
require 'legion/json'
require 'legion/logging'
require 'legion/logging/helper'
require 'legion/apollo/local'
require 'legion/extensions/agentic/executive/goal_management/helpers/source_evidence'
require 'legion/extensions/agentic/social/calibration'
require 'legion/extensions/mesh/helpers/preference_profile'
require 'legion/extensions/tick'
require 'legion/extensions/mind_growth/helpers/phase_allocator'
require 'sequel'
require 'timeout'
require 'legion/settings'
require 'legion/gaia/version'
require 'legion/gaia/tick_history'
require 'legion/gaia/workflow'
require 'legion/gaia/routes'
require 'legion/gaia/advisory'
require 'legion/gaia/audit_observer'
require 'legion/gaia/settings'
require 'legion/gaia/teams_auth'
require 'legion/gaia/runner_host'
require 'legion/gaia/sensory_buffer'
require 'legion/gaia/phase_wiring'
require 'legion/gaia/registry'
require 'legion/gaia/input_frame'
require 'legion/gaia/output_frame'
require 'legion/gaia/channel_adapter'
require 'legion/gaia/channel_registry'
require 'legion/gaia/channel_aware_renderer'
require 'legion/gaia/output_router'
require 'legion/gaia/session_store'
require 'legion/gaia/channels/cli_adapter'
require 'legion/gaia/channels/teams_adapter'
require 'legion/gaia/channels/slack_adapter'
require 'legion/gaia/notification_gate'
require 'legion/gaia/notification_gate/schedule_evaluator'
require 'legion/gaia/proactive'
require 'legion/gaia/offline_handler'
require 'legion/gaia/proactive_dispatcher'
require 'legion/gaia/bond_registry'
require 'legion/gaia/bond_tracker'
require 'legion/gaia/death_protocol'
require 'legion/gaia/behavioral_synapse'
require 'legion/gaia/gut'
require 'legion/gaia/anticipation'
require 'legion/gaia/partner_model'
require 'legion/gaia/disclosure'
require 'legion/gaia/visible_growth'
require 'legion/gaia/tracker_persistence'
require 'legion/gaia/response_attribution'
require 'legion/gaia/feedback_recovery'
require 'legion/gaia/calibration_tracker'
require 'legion/gaia/router'
require 'legion/gaia/mind/interface'
require 'legion/gaia/mind/dream_jobs'
require 'legion/gaia/mind/bootstrap'
require 'legion/gaia/lifecycle'

module Legion
  module Gaia # rubocop:disable Metrics/ModuleLength
    Operations = ::Data.define(:phase, :active, :drained)
    UNSUPPLIED = Object.new.freeze
    private_constant :Operations, :UNSUPPLIED
    @operations = Concurrent::AtomicReference.new(Operations.new(phase: :stopped, active: 0, drained: nil))
    @tick_active = Concurrent::AtomicBoolean.new(false)

    class << self # rubocop:disable Metrics/ClassLength
      include Legion::Logging::Helper
      include Legion::Gaia::TeamsAuth
      include Legion::Gaia::Mind::Interface
      include Legion::Gaia::Mind::DreamJobs
      include Legion::Gaia::Mind::Bootstrap
      include Legion::Gaia::FeedbackRecovery
      include Legion::Gaia::Lifecycle

      attr_reader :sensory_buffer, :registry, :channel_registry, :output_router, :session_store,
                  :router_bridge, :agent_bridge, :last_valences,
                  :tick_history, :tick_count

      # The host admits trusted in-process callbacks and explicit owner
      # routes. Generic dispatch must not expose operator-only file approval.
      def remote_invocable?(**) = false

      def proactive_dispatcher(**)
        @proactive_dispatcher ||= Legion::Gaia::ProactiveDispatcher.new
      end

      def advise(conversation_id:, caller:, messages: [], exchange_id: nil, context_key: nil, same_turn: false, **)
        with_active_operation(fallback: nil) do
          Legion::Gaia::Advisory.advise(conversation_id: conversation_id, messages: messages, caller: caller,
                                        exchange_id: exchange_id, context_key: context_key, same_turn: same_turn)
        end
      end

      def boot(mode: nil, agent_id: nil, research: nil, current_source: nil, **)
        Legion::Gaia::Settings.normalize!(values: Legion::Settings[:gaia])
        agent_id = configured_agent_id(agent_id)
        validate_agent!(agent_id)
        return status if started?
        return { started: false, reason: :shutting_down } if shutdown_pending?

        @mode = mode || (Legion::Settings[:gaia][:router][:mode] ? :router : :agent)
        @shutting_down = false
        @quiescing_phase_handlers_cache = nil
        log.info("Legion::Gaia booting mode=#{@mode}")

        reset_runtime_trackers
        if router_mode?
          boot_router
        else
          @current_source = owner_source_callback(current_source: current_source)
          initialize_mind(agent_id)
          boot_agent
        end

        @operations.set(Operations.new(phase: :running, active: 0, drained: nil))
        @started = true
        Legion::Settings[:gaia][:connected] = true
        refresh_bootstrap unless router_mode?
        bind_owner_goal_operations(research: research) unless router_mode?
        bind_dream_operations unless router_mode?
        bind_growth_probe unless router_mode?

        register_routes
        check_teams_auth
        # Optional event bus supplied by the LegionIO host when running as a service.
        if !router_mode? && @persistence_ready && defined?(Legion::Events)
          Legion::Events.emit('gaia.started', agent_id: @agent_id)
        end

        log.info("Legion::Gaia booted mode=#{@mode} summary=#{boot_summary}")
      end

      def router_mode?(**)
        @mode == :router
      end

      # The host hands this local capability to Memory, never to event
      # payloads. Reopening the same agent creates a different generation.
      def memory_snapshot_scope(owner: nil, **)
        return unless started? && !router_mode? && !shutting_down? && @persistence_ready
        return unless @snapshot_generation && Legion::Gaia::Mind::Store.valid_id?(value: @agent_id)
        return if owner && owner != @installation_owner
        return unless mind && private_capability?(capability: :learn)
        return unless Legion::Gaia::BondRegistry.lifecycle_ready?

        { agent_id: @agent_id, generation: @snapshot_generation }.freeze
      end

      def shutdown(**)
        log.info('Legion::Gaia shutting down')
        return { stopped: false, quiescing: true } if quiesce_heartbeats

        finalize_shutdown
      end

      def started?(**)
        @started == true && @operations.get.phase == :running
      end

      def shutting_down?(**)
        @shutting_down == true || shutdown_pending?
      end

      def shutdown_pending?(**)
        %i[draining deferred finalizing retryable].include?(@operations.get.phase)
      end

      def shutdown_retryable?(**)
        @operations.get.phase == :retryable
      end

      # Count work for shutdown. Requests never wait on one another.
      def with_active_operation(fallback:, **)
        return fallback unless begin_heartbeat

        begin
          yield
        ensure
          finish_heartbeat
        end
      end

      def heartbeat(schedule_dream: false, **, &submit)
        with_active_operation(fallback: { error: :not_started }) do
          return { error: :router_only } if router_mode?

          Legion::Gaia::Settings.validate!(values: Legion::Settings[:gaia])
          job = nil
          result = with_tick_admission do
            execute_heartbeat(schedule_dream: schedule_dream == true && !submit.nil?) do |tick, signals|
              job = dream_job(result: tick) || goal_job(result: tick, signals: signals) if submit
            end
          end
          return { status: :skipped, reason: :in_flight } unless result

          if job
            submission = submit.call(**job) { discard_job(job) }
            accepted = submission && !(submission.is_a?(Hash) && submission[:success] == false)
          end
          try_dispatch_pending(result: result)
          result
        ensure
          discard_job(job) if job && !accepted
        end
      end

      # Keep the released positional call and current named callers on one path.
      def ingest(frame = UNSUPPLIED, input_frame: UNSUPPLIED, previous_response: nil, mesh_session: nil, **, &history)
        if frame.equal?(UNSUPPLIED) == input_frame.equal?(UNSUPPLIED)
          raise ArgumentError, 'supply exactly one input_frame'
        end

        input_frame = frame if input_frame.equal?(UNSUPPLIED)
        raise ArgumentError, 'input_frame is required' unless input_frame

        return { ingested: false, learned: false, reason: :not_started } unless started?

        Legion::Gaia::Settings.validate!(values: Legion::Settings[:gaia])
        owner_bridge = @agent_bridge
        if mesh_session
          if router_mode? || !owner_bridge&.current_session?(session: mesh_session)
            return { ingested: false, learned: false, reason: :stale_session }
          end
        elsif router_mode?
          bridge = @router_bridge
          return { ingested: false, learned: false, reason: :not_started } unless bridge
          if input_frame.human_direct? && excluded_turn?(metadata: input_frame.metadata)
            return { ingested: false, learned: false, reason: :excluded }
          end

          return bridge.route_inbound(input_frame: input_frame).merge(ingested: false, learned: false)
        end

        generation = @snapshot_generation
        understand_frame(frame: input_frame, previous_response: previous_response, history: history) do |interpretation|
          commit_input(input_frame: input_frame, interpretation: interpretation, mesh_session: mesh_session,
                       bridge: owner_bridge, generation: generation)
        end
      end

      def commit_input(input_frame:, interpretation:, bridge:, generation:, mesh_session: nil, **)
        rejected = { ingested: false, learned: false }
        with_active_operation(fallback: rejected.merge(reason: :not_started)) do
          return rejected.merge(reason: :router_only) if router_mode?
          unless @snapshot_generation.equal?(generation) && @agent_bridge.equal?(bridge)
            return rejected.merge(reason: :stale_session)
          end

          identity = input_frame.authenticated_identity
          rejection = input_rejection(input_frame: input_frame, identity: identity)
          return rejected.merge(reason: rejection) if rejection
          return accept_frame(input_frame, identity, interpretation) unless bridge
          return rejected.merge(reason: :duplicate) if @inflight_routes.put_if_absent(input_frame.id, true)

          begin
            return rejected.merge(reason: :duplicate) if @input_routes.get.key?(input_frame.id)
            if mesh_session && !bridge.staged_input?(input_frame: input_frame, session: mesh_session)
              return rejected.merge(reason: :stale_session)
            end

            result = accept_frame(input_frame, identity, interpretation, mesh_session: mesh_session)
            if mesh_session && result[:ingested]
              committed = bridge.commit_reply!(input_frame: input_frame, session: mesh_session, accepted: true)
              return rejected.merge(reason: :stale_session) unless committed == :committed
            end
            result
          ensure
            @inflight_routes.delete(input_frame.id)
          end
        end
      end
      private :commit_input

      def input_rejection(input_frame:, identity:, **)
        if input_frame.human_direct?
          return :excluded if excluded_turn?(metadata: input_frame.metadata)

          config = Legion::Settings[:gaia]
          return :learning_paused if identity && (config[:enabled] != true || config[:learning][:enabled] != true)

          if input_frame.text?
            return :unattributed_identity unless input_frame.bound_human?(identity: identity)
            return :storage_unavailable unless @persistence_ready && @mind_store&.current?
          end
          return :contained unless private_capability?(capability: :learn)
        end
        :identity_blocked if identity && identity_lifecycle_blocked?(identity: identity)
      end
      private :input_rejection

      def respond(content:, channel_id:, in_reply_to: nil, session_continuity_id: nil, metadata: {},
                  advisory_id: nil, applied: nil, **)
        return { delivered: false, reason: :gaia_shutting_down } if shutdown_pending?

        bridge = @agent_bridge
        route = @input_routes&.get&.dig(in_reply_to)
        if route && route[:channel_id] == channel_id
          if bridge && (applied || advisory_id) && !reply_destination?(route: route, metadata: metadata)
            return { delivered: false, published: false, reason: :unmatched_reply }
          end
          if route[:identity] && identity_lifecycle_blocked?(identity: route[:identity])
            return { delivered: false,
                     reason: :identity_blocked }
          end

          metadata = metadata.merge(route[:metadata]).merge(identity: route[:identity],
                                                            context_key: route[:context_key])
        end

        frame = Legion::Gaia::OutputFrame.new(
          content: content,
          channel_id: channel_id,
          in_reply_to: in_reply_to,
          session_continuity_id: session_continuity_id,
          metadata: metadata
        )

        log.debug('[gaia] action=respond')
        dispatch_reply(frame: frame, bridge: bridge, advisory_id: advisory_id, applied: applied)
      end

      def dispatch_reply(frame:, bridge:, advisory_id:, applied:, **)
        if !advisory_id.nil? || !applied.nil?
          return { success: false, delivered: false, published: false, reason: :invalid_delivery } unless bridge

          with_active_operation(fallback: { published: false, reason: :not_started }) do
            bridge.publish_output(output_frame: frame, advisory_id: advisory_id, applied: applied)
          end
        elsif bridge
          bridge.publish_output(output_frame: frame)
        else
          @output_router&.route(output_frame: frame) || { delivered: false, reason: :no_router }
        end
      end
      private :dispatch_reply

      def reply_destination?(route:, metadata:, **)
        expected = route[:metadata].merge(identity: route[:identity], context_key: route[:context_key])
        metadata.slice(*expected.keys).all? { |key, value| expected[key] == value }
      end
      private :reply_destination?

      def erase_attribution!(identity:, **)
        result = Legion::Gaia::ResponseAttribution.erase_partner!(identity: identity, store: apollo_local_store)
        return result unless result.is_a?(Hash) && result[:erased]

        @calibration_runners&.delete(identity.to_s)
        Legion::Gaia::TrackerPersistence.unregister_tracker(name: [:calibration, identity.to_s])
        @sensory_buffer&.erase_identity!(identity: identity)
        @tick_history&.erase_identity!(identity: identity)
        @registry&.clear_tick_results!(identity: identity)
        @notification_gate&.erase_identity!(identity: identity)
        @proactive_dispatcher&.erase_identity!(identity: identity)
        clear_identity_context(identity: identity.to_s)
        result
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.erase_attribution')
        { erased: false, durable: false, identity: identity, reason: :erase_failed }
      end

      def record_advisory_meta(advisory_id:, identity:, advisory_types:, applied:, **)
        return { recorded: false, reason: :not_started } unless started?
        return { recorded: false, reason: :contained } unless private_capability?(capability: :learn)

        config = Legion::Settings[:gaia]
        return { recorded: false, reason: :learning_paused } if config[:enabled] != true ||
                                                                config[:learning][:enabled] != true

        runner = calibration_runner_for(identity: identity)
        return { recorded: false, reason: :scoped_calibration_unavailable } unless runner

        result = runner.record_advisory_meta(advisory_id: advisory_id, identity: identity, agent_id: @agent_id,
                                             advisory_types: advisory_types, applied: applied)
        { recorded: result.is_a?(Hash) && result[:success] == true }
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.record_advisory_meta')
        { recorded: false, reason: :calibration_failed }
      end

      # Resolve a reply-only continuation from a prior delivery without
      # treating the supplied response ID as a conversation or principal.
      def response_conversation(identity:, response_id:, project: nil, conversation_id: nil, **)
        return unless Legion::Gaia::Mind::Store.valid_id?(value: response_id)
        return unless project.nil? || Legion::Gaia::Mind::Store.valid_id?(value: project)

        result = with_mind(identity, {}) do
          key = project ? @mind_store.digest(parts: ['project', project]) : Legion::Gaia::Mind::Experience::GLOBAL
          conversation = Legion::Gaia::ResponseAttribution.response_conversation(
            identity: identity, response_id: response_id, context_key: key,
            dialogue_scope: @mind_store.dialogue_scope(identity: identity)
          )
          { conversation_id: conversation }
        end
        return if conversation_id && conversation_id != result[:conversation_id]

        result[:conversation_id] if Legion::Gaia::Mind::Store.valid_id?(value: result[:conversation_id])
      end

      def social_task_evidence(identity:, context_key:, conversation_id:, exchange_id:, **)
        result = with_mind(identity, {}) do |active|
          next {} if shutting_down?

          active.task_evidence(identity: identity, context_key: context_key, conversation_id: conversation_id,
                               exchange_id: exchange_id)
        end
        result.key?(:task_evidence) ? result : {}
      end

      def attachment_reflection(identity:, context_key:, for_action: false, dream_scope: nil,
                                conversation_id: nil, exchange_id: nil, **)
        with_mind(identity, { status: :unavailable }) do |active|
          next { status: :skipped, reason: :shutting_down } if shutting_down?
          next { status: :unavailable, reason: :contained } if for_action && !private_capability?(capability: :pursue)

          if dream_scope
            current = active.dream_context(identity: identity, context_key: context_key)
            next { status: :skipped, reason: :stale_dream } unless current && current[:scope] == dream_scope
          end

          active.attachment_reflection(identity: identity, context_key: context_key,
                                       conversation_id: conversation_id, exchange_id: exchange_id)
        end
      end

      # The host owns its authenticated corpus principal. A reference label
      # or an opaque GAIA owner key cannot authorize a corpus read.
      def citation_status(store:, owner:, sources:, spans: nil, verify: nil, **)
        if spans || verify
          evidence = Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::SourceEvidence
          return :unavailable unless verify && evidence.valid_spans?(spans:, sources:)
        end

        valid = check_sources(store:, owner:, sources:, spans:)
        return :stale if valid == false
        return :unavailable if verify && !valid.is_a?(Array)

        valid = verify.call(texts: valid) if verify
        return :current if valid == true

        valid == false ? :unsupported_details : :unavailable
      end

      def advisory_current?(advisory_id:, identity:, conversation_id:, exchange_id:, context_key:, agent_id: nil,
                            delivered: false, **)
        return false unless [advisory_id, conversation_id, exchange_id, context_key].all? do |value|
          Legion::Gaia::Mind::Store.valid_id?(value: value)
        end

        result = with_mind(identity, {}) do |active|
          next {} unless private_capability?(capability: :reason, additional: [:learn])
          next {} if agent_id && agent_id != @agent_id

          if delivered == true
            revision = Legion::Gaia::Advisory.build_advisory(identity:, conversation_id:, exchange_id:, context_key:,
                                                             same_turn: true, revision_only: true)
            next { current: revision == advisory_id }
          end

          selected = selection_current?(identity: identity, advisory_id: advisory_id) do |revision|
            # A late interpretation can add evidence after a first greeting
            # was proposed. Only that input's own unconsumed notice can survive.
            next false unless Legion::Gaia::ResponseAttribution.onboarding_only?(
              identity: identity, advisory_id: advisory_id, revision: revision
            )

            token = @mind_store.digest(parts: ['input', conversation_id, exchange_id])
            @mind_store.observed?(identity: identity, event: ['interpretation', token])
          end
          next {} unless selected

          scope = { conversation_id: conversation_id, exchange_id: exchange_id, context_key: context_key,
                    dialogue_scope: @mind_store.dialogue_scope(identity: identity) }
          current = Legion::Gaia::ResponseAttribution.advisory_current?(
            advisory_id: advisory_id, identity: identity, scope: scope
          ) do |item|
            active.current_prompt?(identity: identity, item: item, conversation_id: conversation_id,
                                   exchange_id: exchange_id)
          end
          { current: current }
        end
        log.debug('Advisory delivery check', advisory_id: advisory_id, current: result[:current] == true)
        result[:current] == true
      end

      def record_response_applied(advisory_id:, identity:, applied:, **, &)
        return { recorded: false, reason: :not_started } unless started?
        return { recorded: false, reason: :contained } unless private_capability?(capability: :read)
        return { recorded: false, reason: :unattributed_identity } if identity.to_s.strip.empty?
        return { recorded: false, reason: :identity_blocked } if identity_lifecycle_blocked?(identity: identity.to_s)

        with_active_operation(fallback: { recorded: false, reason: :not_started }) do
          config = Legion::Settings[:gaia]
          return { recorded: false, reason: :learning_paused } if config[:enabled] != true ||
                                                                  config[:learning][:enabled] != true

          unless private_capability?(capability: :reason, additional: [:learn])
            return { recorded: false, reason: :contained }
          end

          reason = stale_delivery_reason(advisory_id: advisory_id, identity: identity, applied: applied)
          return { recorded: false, reason: reason } if reason

          result = Legion::Gaia::ResponseAttribution.record_applied(
            advisory_id: advisory_id, identity: identity, applied: applied, store: apollo_local_store,
            dialogue_scope: dialogue_scope(identity: identity), &
          )
          mind&.recover_exposures(identity: identity) if result[:durable]
          result
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.record_response_applied')
        { recorded: false, reason: :receipt_failed }
      end

      def stale_delivery_reason(advisory_id:, identity:, applied:, **)
        unless applied.is_a?(Hash) && Array(applied[:visible_adjustment_ids]).any?
          return :correlation_mismatch unless selection_current?(identity: identity, advisory_id: advisory_id)

          return
        end
        return :stale_prompt unless Legion::Gaia::Mind::Store.valid_id?(value: applied[:response_id])

        mind&.recover_exposures(identity: identity)
        current = advisory_current?(advisory_id: advisory_id, identity: identity,
                                    conversation_id: applied[:conversation_id],
                                    exchange_id: applied[:exchange_id], context_key: applied[:context_key])
        :stale_prompt unless current
      end
      private :stale_delivery_reason

      def selection_current?(advisory_id:, identity:, **)
        source = Legion::Gaia::ResponseAttribution.selection_for(identity: identity, advisory_id: advisory_id)
        return true unless source

        revision = Legion::Gaia::Advisory.build_advisory(
          identity: identity, conversation_id: source[:conversation_id], exchange_id: source[:exchange_id],
          context_key: source[:context_key], revision_only: true, previous: source
        )
        return true if source[:revision] == revision

        if revision == :after_interpretation && source[:agent_id] == @agent_id
          turn = source.slice(:conversation_id, :exchange_id)
          return false unless mind&.latest_request?(identity:, **turn, context_key: source[:context_key] || 'global')

          token = @mind_store.digest(parts: ['input', source[:conversation_id], source[:exchange_id]])
          return @mind_store.observed?(identity:, event: ['interpretation', token])
        end

        log.debug('Advisory selection changed', advisory_id: advisory_id)
        return false unless block_given? && revision.is_a?(String) && source[:agent_id] == @agent_id

        yield(source[:revision])
      end
      private :selection_current?

      def status(identity: nil, **)
        return { started: false } unless started?

        tick = Legion::Settings[:gaia][:tick]
        base_status.merge(router_status).merge(
          persistence_ready: @persistence_ready == true,
          learning_ready: !mind.nil? && @persistence_ready == true && private_capability?(capability: :learn),
          coldstart: installation_progress,
          proactive: proactive_dispatcher.status,
          capabilities: @registry&.capabilities_for(identity: identity,
                                                    enabled_optional_phases: tick[:enabled_optional_phases])
        )
      end

      # Legacy readers can preview the next line. Only an acknowledged
      # delivery may consume it.
      def drain_growth_frames(identity:, conversation_id: nil, context_key: 'global', **)
        scope = dialogue_scope(identity: identity)
        return [] unless scope

        item = Legion::Gaia::ResponseAttribution.growth_prompt(
          identity: identity, conversation_id: conversation_id, context_key: context_key, dialogue_scope: scope
        )
        Array(item&.dig(:text))
      end

      def tick_page(identity:, project: nil, conversation_id: nil, limit: nil, **)
        empty = { events: [], summary: {} }
        return empty unless started? && private_capability?(capability: :read)
        return empty unless Legion::Gaia::Mind::Store.valid_id?(value: identity)
        return empty if identity_lifecycle_blocked?(identity: identity)

        key = Legion::Gaia::Mind::Experience::GLOBAL
        unless project.nil?
          return empty unless @mind_store&.current? && Legion::Gaia::Mind::Store.valid_id?(value: project)

          key = @mind_store.digest(parts: ['project', project])
        end
        tick_history&.page(identity: identity, context_key: key, conversation_id: conversation_id,
                           limit: limit) || empty
      end

      def tick_result_for(identity:, conversation_id:, context_key: nil, exchange_id: nil, **)
        return nil unless started? && @registry
        return nil unless private_capability?(capability: :read)
        return nil if identity.to_s.strip.empty? || identity_lifecycle_blocked?(identity: identity.to_s)

        generation = partner_scope(identity: identity) if @mind_store
        return if @mind_store && !generation

        @registry.tick_result_for(identity: identity, conversation_id: conversation_id,
                                  context_key: context_key, generation: generation, exchange_id: exchange_id)
      end

      def calibration_runner_for(identity:, create: true, **)
        return nil unless private_capability?(capability: :read)
        return nil if identity.to_s.strip.empty? || identity_lifecycle_blocked?(identity: identity.to_s)

        runners = @calibration_runners
        return unless runners

        known = runners[identity.to_s]
        return known if known
        return nil unless create

        registry = Legion::Extensions::Agentic::Social::Calibration::Helpers::CalibrationRegistry.new
        runner = Legion::Extensions::Agentic::Social::Calibration::Client.new(calibration_registry: registry)
        provider = registry.for(identity: identity, agent_id: @agent_id)
        tracker = Legion::Gaia::CalibrationTracker.new(identity: identity, tracker: provider)
        store = apollo_local_store
        return nil unless store && tracker.from_apollo(store: store)

        return unless @calibration_runners.equal?(runners) && private_capability?(capability: :read)
        return if identity_lifecycle_blocked?(identity: identity.to_s)

        existing = runners.put_if_absent(identity.to_s, runner)
        return existing if existing

        Legion::Gaia::TrackerPersistence.register_tracker(name: [:calibration, identity.to_s], tracker: tracker,
                                                          tags: %w[bond calibration])
        if !@calibration_runners.equal?(runners) || identity_lifecycle_blocked?(identity: identity.to_s)
          runners.delete_pair(identity.to_s, runner)
          Legion::Gaia::TrackerPersistence.unregister_tracker(name: [:calibration, identity.to_s], tracker: tracker)
          return
        end
        runner
      end

      def observe_from_pipeline(caller:, exchange_id:, **)
        return unless started?

        return { observed: false, reason: :contained } unless private_capability?(capability: :learn)

        config = Legion::Settings[:gaia]
        return { observed: false, reason: :learning_paused } if config[:enabled] != true ||
                                                                config[:learning][:enabled] != true

        identity = Legion::Gaia::Advisory.human_identity(caller: caller)
        return { observed: false, reason: :unattributed_identity } unless identity
        return { observed: false, reason: :identity_blocked } if identity_lifecycle_blocked?(identity: identity.to_s)
        return { observed: false, reason: :unattributed_exchange } if exchange_id.to_s.empty?

        observed = mark_pipeline_observation(identity: identity, exchange_id: exchange_id, kind: :pipeline)
        return { observed: false, reason: :duplicate } unless observed

        # This hook reports a returned pipeline result, not another human interaction.
        # InputFrame ingestion owns reinforcement and coldstart observation counting.
        { observed: true, identity: identity.to_s, exchange_id: exchange_id }
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.observe_from_pipeline')
        { observed: false, reason: :observation_failed }
      end

      def mark_pipeline_observation(identity:, exchange_id:, kind:, **)
        observations = @pipeline_observations
        return false if exchange_id.nil? || !observations

        key = [identity.to_s, exchange_id.to_s].freeze
        limit = Legion::Settings[:gaia][:pipeline_observation][:max_tracked]
        recorded = observations.update do |prior|
          return false if prior.dig(key, kind)

          event = prior.fetch(key, {}).merge(kind => true).freeze
          next_set = prior.merge(key => event)
          (next_set.size - limit).times { next_set.shift }
          next_set.freeze
        end
        recorded.dig(key, kind)
      end

      def partner_observations(**)
        @partner_observations&.get
      end

      private

      def check_sources(store:, owner:, sources:, spans: nil, &ready)
        provider = @current_source
        evidence = Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::SourceEvidence
        return unless provider && evidence.valid_batch?(sources:)
        return unless citation_access?(store:, owner:, &ready)

        confirmed = nil
        authorized_owner = lambda do |identity:, **|
          next false unless Legion::Gaia::Mind::Store.valid_id?(value: identity) && store.owner_key(identity:) == owner
          next false unless citation_access?(store:, owner:, &ready)
          next false unless store.authorized?(identity:, capability: :read)

          confirmed = identity.dup.freeze
          true
        end
        quotes = nil
        valid = if spans
                  provider.call(worker_id: @agent_id, authorized_owner:, sources:, spans:) do |passages|
                    quotes = passages
                  end
                else
                  provider.call(worker_id: @agent_id, authorized_owner:, sources:)
                end
        return unless confirmed && authorized_owner.call(identity: confirmed)
        return valid unless spans

        confirmed_passages(valid:, quotes:)
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: :check_goal_citations)
        nil
      end

      # A rejection before the provider found any passages is a stale
      # binding. A grant lost after yielding text authorizes no replacement.
      def confirmed_passages(valid:, quotes:)
        return false if valid == false && quotes.nil?

        quotes if valid == true
      end

      def citation_access?(store:, owner:, &ready)
        return false unless current_mind_store?(store: store)
        return false if Legion::Data::Local.connection.in_transaction?
        return false unless mind && work_owner?(owner: owner)
        return false unless private_capability?(capability: :reason, additional: %i[learn pursue])
        return false unless Legion::Settings[:gaia][:learning][:pursue_goals]
        return false unless Legion::Settings[:extensions][:knowledge][:enabled]

        executive = Legion::Extensions::Agentic::Executive
        unless Legion::Settings[:extensions][:agentic][:executive][:goal_management][:research][:stages][:work]
          return false
        end
        return false unless executive::GoalManagement::Research.available_tools.include?(executive::KNOWLEDGE_RETRIEVE)

        !ready || ready.call
      end

      def goal_source_check(wake:)
        store = @mind_store
        lambda do |sources:, current:, operation_id:, spans: nil, **, &consume|
          next false unless operation_id == wake[:id]
          next false if spans && !(consume && spans.is_a?(Array) && spans.any?)

          result = check_sources(store:, owner: wake[:owner], sources:, spans:) { goal_ready?(wake) && current.call }
          next result == true unless spans
          next false unless result.is_a?(Array) && result.size == spans.size

          # Release excerpts only to this live verification after the source
          # lookup and the host's own principal checks have both finished.
          consume.call(result)
          true
        end
      end

      def validate_agent!(requested)
        return if requested.nil?
        unless Legion::Gaia::Mind::Store.valid_id?(value: requested)
          raise Legion::Gaia::InvalidAgentError, 'agent_id must be a stable non-default identifier'
        end
        return if !started? || @agent_id == requested

        raise Legion::Gaia::InvalidAgentError, 'shut down the active GAIA before changing agent_id'
      end

      def accept_frame(frame, identity, interpretation, mesh_session: nil)
        session = input_session(frame, identity)
        conversation_id = frame.metadata[:conversation_id] || session&.id
        exchange_id = frame.metadata[:exchange_id] || frame.id
        if frame.human_direct? && frame.text?
          lesson = learn_input(frame, identity, conversation_id, exchange_id, interpretation)
          unless lesson[:recorded] == true
            return unrecorded_contact(lesson: lesson, session_id: session&.id, identity: identity,
                                      conversation_id: conversation_id, exchange_id: exchange_id,
                                      project: frame.metadata[:project])
          end
          lesson = lesson.merge(interpretation.to_h.slice(:assistant_echo))
        elsif identity && !mark_pipeline_observation(identity: identity, exchange_id: exchange_id, kind: :input)
          return { ingested: false, learned: false, reason: :duplicate, session_id: session&.id }
        end

        return { ingested: false, learned: false, reason: :stale_session } if stale_lesson?(identity, lesson)

        scope = { conversation_id: conversation_id, exchange_id: exchange_id }
        result = publish_input(frame: frame, identity: identity, lesson: lesson, session: session,
                               mesh_session: mesh_session, scope: scope)
        return result unless result[:ingested] && lesson

        status = interpretation_status(identity: identity, project: frame.metadata[:project],
                                       scope: scope, input: lesson, view: interpretation)
        result[:interpretation_status] = status if status
        result
      end

      def publish_input(frame:, identity:, lesson:, session:, mesh_session:, scope:, **)
        @session_store.touch(session_id: session.id, channel_id: frame.channel_id) if session
        signal = frame.to_signal.merge(scope, identity: identity)
        submitted = frame.metadata[:submitted_exchange_id]
        signal[:submitted_exchange_id] = submitted if submitted
        details = contact_receipt(frame: frame, identity: identity, scope: scope, lesson: lesson, signal: signal)
        if (mesh_session && !@agent_bridge&.staged_input?(input_frame: frame, session: mesh_session)) ||
           (identity && identity_lifecycle_blocked?(identity: identity))
          return { ingested: false, learned: false, reason: :stale_session }
        end

        remember_input_route(input_frame: frame, identity: identity, context_key: lesson&.dig(:scope))
        @sensory_buffer.push(signal: signal)
        observed = lesson&.dig(:recorded) == true
        learned = observed && Array(details[:evidence_changes]).any?
        log.debug do
          "[gaia] action=buffer_input conversation_id=#{scope[:conversation_id]} exchange_id=#{scope[:exchange_id]} " \
            "channel=#{frame.channel_id} observed=#{observed} learned=#{learned} depth=#{@sensory_buffer.size}"
        end
        { ingested: true, observed: observed, learned: learned, status: observed ? :accepted : :signal_only,
          buffer_depth: @sensory_buffer.size, session_id: session&.id,
          exchange_id: submitted || scope[:exchange_id], **details }.compact
      end

      def stale_lesson?(identity, lesson)
        return false unless identity
        return true if identity_lifecycle_blocked?(identity: identity)

        lesson && @mind_store.partner_scope(identity: identity) != lesson[:generation]
      end

      def unrecorded_contact(lesson:, session_id:, identity:, conversation_id:, exchange_id:, project:, **)
        response = { ingested: false, learned: false, session_id: session_id, **lesson.slice(:reason, :same_turn) }
        return response unless lesson[:reason] == :duplicate && lesson[:same_turn] == true

        key = project ? @mind_store.digest(parts: ['project', project]) : Legion::Gaia::Mind::Experience::GLOBAL
        receipt = mind&.commit_contact_trace(identity: identity, conversation_id: conversation_id,
                                             exchange_id: exchange_id, context_key: key)
        response[:interaction_trace] = receipt.slice(:stored, :durable, :pending, :reason) if receipt
        response
      end

      def contact_receipt(frame:, identity:, scope:, lesson:, signal:, **)
        unless lesson
          signal[:signal_only] = true
          return {}
        end

        discard_project_inputs(identity: identity, context_key: lesson[:scope]) if lesson[:history_changed]
        trace = observe_interlocutor(frame, identity, **scope, lesson: lesson)
        signal.merge!(domain: lesson[:task], context_key: lesson[:scope])
        outcome = record_confirmed_outcome(input_frame: frame, identity: identity, generation: lesson[:generation],
                                           conversation_id: scope[:conversation_id], context_key: lesson[:scope])
        details = lesson.slice(:task, :interpreted, :evidence_changes, :history_scope, :history_changed, :withdrawal)
        details[:evidence_changes] = Array(details[:evidence_changes]) | [:feedback] if trace&.dig(:feedback_recorded)
        details[:reason] = trace[:feedback_reason] if trace&.dig(:feedback_reason)
        details[:cognitive_outcome] = outcome
        if trace.is_a?(Hash) && trace.key?(:stored)
          details[:interaction_trace] = trace.slice(:stored, :durable, :pending, :reason)
        end
        details
      end

      # Only invalidate the project whose evidence was corrected. Other
      # pending inputs, including this person's other projects, stay in order.
      def discard_project_inputs(identity:, context_key:, **)
        return unless context_key

        @sensory_buffer.erase_identity!(identity: identity, context_key: context_key)
        @tick_history.erase_identity!(identity: identity, context_key: context_key)
        @registry.clear_tick_results!(identity: identity, context_key: context_key)
        @input_routes&.update do |routes|
          routes.reject { |_id, row| row[:identity] == identity && row[:context_key] == context_key }.freeze
        end
        @partner_observations&.update do |observations|
          observations.reject { |row| row[:identity] == identity && row[:context_key] == context_key }.freeze
        end
      end

      # Skip an overlapping tick without queuing a request behind work in flight.
      def with_tick_admission(**)
        return unless @tick_active.make_true

        begin
          yield
        ensure
          @tick_active.make_false
        end
      end

      def bind_growth_probe
        boot = @started_at
        active = @registry
        Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.probe = lambda do |phase:, run:, **|
          next unless started? && boot.equal?(@started_at)

          active.isolated_phase_probe(phase: phase, run: run)
        end
      end

      def quiesce_heartbeats
        drained = Concurrent::Event.new
        claimed = @operations.update do |state|
          return true unless %i[running stopped retryable].include?(state.phase)

          state.with(phase: :draining, drained: drained)
        end
        @shutting_down = true
        @started = false
        Legion::Extensions::Agentic::Learning::TurnJobs.reset! unless router_mode?
        Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.probe = nil unless router_mode?
        Legion::Extensions::Coldstart::Helpers::Bootstrap.verify_with { nil } unless router_mode?
        Legion::Settings[:gaia][:connected] = false
        @tick_unavailable_warned = false
        wait_for_active_heartbeats
        settled = @operations.update do |state|
          state.with(phase: state.active.zero? ? :finalizing : :deferred)
        end
        settled.phase == :deferred
      ensure
        # An interrupted wait has handed finalization to neither caller nor worker.
        @operations.update { |state| state.with(phase: :retryable) } if claimed && !settled
      end

      def finalize_shutdown
        complete = false
        if @registry && @persistence_ready && !router_mode?
          unless flush_trackers_on_shutdown
            return { stopped: false, quiescing: true, retryable: true, reason: :tracker_flush_failed }
          end

          @persistence_ready = false
        end
        @router_bridge&.stop
        @agent_bridge&.stop
        @notification_gate&.clear!
        @proactive_dispatcher&.clear!
        @channel_registry&.stop_all
        @registry&.reset!
        reset_runtime_trackers
        Legion::Extensions::Coldstart::Helpers::Bootstrap.reset! unless router_mode?
        clear_runtime_state
        complete = true
        log.info('Legion::Gaia shut down')
        { stopped: true, quiescing: false }
      ensure
        # The final heartbeat can own this step after the shutdown caller has
        # returned. Keep boot blocked until the owner actually finishes.
        @operations.set(Operations.new(phase: complete ? :stopped : :retryable, active: 0, drained: nil))
      end

      def clear_runtime_state
        unbind_goal_operations unless router_mode?
        unbind_dream_operations unless router_mode?
        @snapshot_generation = nil
        @installation_owner = nil
        @current_source = nil
        @mode = nil
        @mind = nil
        @mind_store = nil
        @containment_ready = false
        @agent_id = nil
        @proactive_dispatcher = nil
        @persistence_ready = false
        @sensory_buffer = nil
        @registry = nil
        @channel_registry = nil
        @output_router = nil
        @session_store = nil
        @notification_gate = nil
        @router_bridge = nil
        @agent_bridge = nil
        @partner_observations = nil
        @next_absence_scan = nil
        @absence_cursor = 0
        @absence_idle_passes = 0
        @last_valences = nil
        @calibration_runners = nil
        @pipeline_observations = nil
        @inflight_routes = nil
        @input_routes = nil
        @tick_history = nil
        @tick_count = nil
        @started_at = nil
        @quiescing_phase_handlers_cache = nil
      end

      def execute_heartbeat(schedule_dream: false, **, &)
        tick = prepare_heartbeat(schedule_dream: schedule_dream)
        return tick if tick[:error]

        dream = tick[:context][:dream]
        schedule_dream!(dream: dream) if schedule_dream && dream
        run_heartbeat(**tick, &)
      end

      def prepare_heartbeat(schedule_dream: false, **)
        return { error: :not_started } if shutting_down?
        return { error: :contained } if @mind_store && !private_capability?(capability: :learn)

        maybe_flush_trackers
        @registry.ensure_wired
        unless @registry.tick_host
          log.warn('[gaia] lex-tick unavailable; retaining signals') unless @tick_unavailable_warned
          @tick_unavailable_warned = true
          return { error: :no_tick_extension }
        end
        @tick_unavailable_warned = false
        restore_idle_clocks
        config = Legion::Settings[:gaia]
        allow_private = !@mind_store.nil? && config[:enabled] == true && config[:learning][:enabled] == true
        signals = @sensory_buffer.drain_scope(allow_private: allow_private)
        if signals.empty? && @sensory_buffer.empty?
          recover_measurement
          context = idle_context(schedule_dream: schedule_dream)
        end
        context ||= heartbeat_context(signals: signals)
        scheduled_tick(context: context, signals: signals)
      end

      def scheduled_tick(context:, signals:, **)
        identity = context[:identity]
        return { error: :identity_blocked } if identity && identity_lifecycle_blocked?(identity: identity)

        key = context[:context_key] || observed_project(signals: signals)
        host = identity ? @registry.tick_host_for(identity: identity, context_key: key) : @registry.tick_host
        handlers = identity ? @registry.phase_handlers_for(identity: identity) : @registry.phase_handlers
        { host: host, handlers: handlers, signals: signals, context: context }
      end

      def idle_context(schedule_dream: false, **)
        return unless learning_active? && @persistence_ready
        return unless Legion::Settings[:gaia][:learning][:prepare_on_idle] == true

        idle = @registry.next_idle_context
        return unless idle && mind

        # Tick can start before extension rediscovery. Do not debit a restored
        # dream's retry clock just because Language is still loading.
        warming = schedule_dream && idle[:mode] == :dormant_active && !Legion::Settings[:client][:ready]
        return if warming && !@registry.phase_handlers_for(identity: idle[:identity])[:dream_narration]

        idle_context_for(idle: idle)
      end

      def idle_context_for(idle:, **)
        return unless idle && !identity_lifecycle_blocked?(identity: idle[:identity])
        return if dream_in_flight?(identity: idle[:identity], context_key: idle[:context_key])

        mind.reconsider_owner(**idle.slice(:identity, :context_key)) if !goal_wake && question_access?
        context = idle.slice(:identity, :context_key).merge(conversation_id: nil, exchange_id: nil,
                                                            partner_observations: [])
        context[:dream] = idle_dream(**idle) if idle[:mode] == :dormant_active
        context
      end

      def run_heartbeat(host:, handlers:, signals:, context:, **)
        receipt = nil
        operation_id = nil
        began = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)
        result = host.execute_tick(signals: signals, phase_handlers: quiescing_phase_handlers(handlers), **context)
        elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - began
        log.debug(conv_id: context[:conversation_id], exchange_id: context[:exchange_id], duration_ms: elapsed) do
          "[gaia] action=run_tick signals=#{signals.size} dreaming=#{!context[:dream].nil?} duration_ms=#{elapsed}"
        end
        return result unless result.is_a?(Hash)

        if context[:dream]
          return { status: :skipped, reason: :stale_dream } unless current_dream?(context: context)

          if context[:dream][:defer]
            operation_id = reserve_dream(host: host, context: context, result: result)
          else
            receipt = commit_dream(host: host, context: context, result: result)
            return rejected_review(receipt) if receipt && receipt != :reviewed
          end
        end
        learn_tick(result, context, signals, host: host) unless shutting_down?
        result = record_scoped_tick(result: result, context: context, signals: signals, host: host)
        finish_tick_work(result: result, handlers: handlers, identity: context[:identity])
        dispatch = operation_id ? result.merge(dream_operation_id: operation_id) : result
        yield dispatch, signals unless result[:error]
        result
      ensure
        # Tick also backs off after an interrupted dream. Persist only the
        # clock, never a failed or stale phase result.
        if signals.empty? && context[:context_key] && receipt != :reviewed
          with_mind(context[:identity], {}, :learn) do |active|
            active.advance_idle_clock(identity: context[:identity], context_key: context[:context_key],
                                      clock: host.idle_clock)
          end
        end
      end

      def rejected_review(status)
        failure = { success: false, status: status, reason: :uncommitted_journal }
        failure.merge(results: { dream_narration: failure })
      end

      # Language admits a journal entry, then Tick reserves its exact clock.
      # Neither publishes success until the private writer has committed.
      def commit_dream(host:, context:, result:, **)
        narration = result.dig(:results, :dream_narration)
        return unless result[:success] == true && narration.is_a?(Hash) && narration[:success] == true
        return unless Legion::Gaia::PhaseWiring.meaningful_result?(result: narration)

        dream = context.fetch(:dream)
        tick = result.fetch(:tick_number)
        return :stale unless host.awaiting_dream?(tick_number: tick)

        started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)
        disposition = :deferred
        dream[:record]&.call do |entry|
          next false unless entry[:success] && entry[:scope] == [context[:identity], dream[:scope]]

          accepted = host.acknowledge_dream!(tick_number: tick) do |clock|
            saved = save_dream(context: context, clock: clock, entry: entry)
            disposition = saved[:reason] == :storage_unavailable ? :failed : :stale
            saved[:recorded] == true
          end
          disposition = :reviewed if accepted[:success] == true
          accepted[:success] == true
        end
        elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - started
        log.info("[gaia] action=commit_dream tick=#{tick} status=#{disposition} duration_ms=#{elapsed}")
        disposition
      end

      def save_dream(context:, clock:, entry:)
        dream = context.fetch(:dream)
        owner = context.fetch(:identity)
        with_mind(owner, { recorded: false }, :learn) do |active|
          next { recorded: false } if @sensory_buffer.pending_identities.include?(owner)
          next { recorded: false } unless understand? && current_policy?(dream)

          pursue = dream[:policy] && work_policy_revision == dream[:policy]
          next { recorded: false } unless Legion::Settings[:gaia][:learning][:prepare_on_idle] == true

          active.commit_review(identity: owner, context_key: context[:context_key], dream: dream,
                               clock: clock, entry: entry, pursue: pursue)
        end
      end

      def observed_project(signals:, **)
        first = signals.first
        return unless first && first[:source_type] == :human_direct && !first[:private] && !first[:signal_only]

        first[:context_key]
      end

      def heartbeat_context(signals:)
        first = signals.first || {}
        last = signals.last || {}
        identity = first[:identity] || first[:principal_id]
        conversation_id = first[:conversation_id]
        context = {
          identity: identity, conversation_id: conversation_id, exchange_id: last[:exchange_id],
          prediction_request: last.dig(:metadata, :prediction_request),
          partner_observations: drain_partner_observations(identity: identity, conversation_id: conversation_id,
                                                           exchange_id: last[:exchange_id])
        }
        if identity && context[:partner_observations].one?
          context[:attention_evidence] = with_mind(identity, {}) do |active|
            evidence = active.attention_evidence(identity: identity, signals: signals,
                                                 observation: context[:partner_observations].first)
            first[:domain] = evidence.domain if evidence && signals.one? && first[:domain] != evidence.domain
            evidence
          end
        end
        requested = Legion::Settings[:gaia][:tick][:enabled_optional_phases]
        unless requested.empty?
          context[:enabled_optional_phases] =
            @registry.supported_optional_phases(identity: identity, requested: requested)
        end
        context
      end

      def record_scoped_tick(result:, context:, signals:, host:)
        scope = context.slice(:identity, :conversation_id, :exchange_id)
        result = result.merge(scope)
        decision = process_dream_proactive(result[:results])
        result[:proactive_outreach] = decision if decision
        key = context[:context_key] || observed_project(signals: signals)
        @tick_history.record(tick_result: result, context_key: key, **scope)
        @tick_count += 1
        generation = Legion::Gaia::PhaseWiring.reflection_generation(context: context, signals: signals)
        @registry.record_tick_result(result: result, context_key: key, host: host, generation: generation,
                                     submitted_exchange_id: signals.last&.dig(:submitted_exchange_id), **scope)
        if result[:results]
          valence = result.dig(:results, :emotional_evaluation, :valence)
          @last_valences = scope[:identity] ? nil : [valence].compact
          log_cognitive_markers(result, signals: signals, observations: context[:partner_observations])
        end
        result
      end

      def finish_tick_work(result:, handlers:, identity:)
        return if shutting_down?

        check_partner_absence(handlers: handlers, anonymous: identity.nil?)
        feed_notification_gate(result) unless identity
        maybe_flush_trackers
      end

      # A phase can suggest outreach, but supplying a proposal, identity or
      # channel does not authorize the model to contact a person.
      def process_dream_proactive(results)
        return unless results.is_a?(Hash)

        entries = results.values_at(:partner_reflection, :action_selection).flatten(1)
        return unless entries.any? { |row| row.is_a?(Hash) && (row[:proactive_outreach] || row[:proactive_suggestion]) }

        { dispatched: false, reason: :no_outreach_grant }
      end

      # Only a completed heartbeat may drain replies. Manual reviews cannot.
      def try_dispatch_pending(result:)
        return unless result.is_a?(Hash) && !result[:error] && !shutting_down?

        @output_router&.process_delayed
        proactive_dispatcher.process_pending
      end

      def remember_input_route(input_frame:, identity:, context_key:)
        limit = Legion::Settings[:gaia][:tick][:signal_capacity]
        route = input_frame.metadata.slice(:conversation_id, :tenant_id, :team_id, :user_id)
        if input_frame.channel_id.to_s == 'slack'
          route[:slack_channel] = input_frame.metadata[:slack_channel]
          route[:slack_thread_ts] = input_frame.metadata[:slack_thread_ts]
        end
        entry = {
          identity: identity, channel_id: input_frame.channel_id, context_key: context_key,
          metadata: route.transform_values { |value| value.is_a?(String) ? value.dup.freeze : value }.freeze
        }.freeze
        @input_routes.update do |routes|
          items = routes.merge(input_frame.id => entry)
          (items.size - limit).times { items.shift }
          items.freeze
        end
      end

      def current_reply?(output_frame:, **)
        return false unless started? && !shutdown_pending?

        identity = output_frame.metadata[:identity]
        return false if identity && !advisory_access?(identity: identity)
        return true unless output_frame.in_reply_to

        route = @input_routes&.get&.dig(output_frame.in_reply_to)
        return false unless route && route[:identity] == identity && route[:channel_id] == output_frame.channel_id

        expected = route[:context_key]
        return false if expected && output_frame.metadata.fetch(:context_key, 'global') != expected

        fields = %i[conversation_id tenant_id team_id user_id slack_channel slack_thread_ts]
        route[:metadata].values_at(*fields) == output_frame.metadata.values_at(*fields)
      end

      def clear_identity_context(identity:)
        @partner_observations&.update { |rows| rows.reject { |row| row[:identity].to_s == identity }.freeze }
        @input_routes&.update { |routes| routes.reject { |_id, row| row[:identity].to_s == identity }.freeze }
        @pipeline_observations&.update { |rows| rows.reject { |(owner, _), _value| owner == identity }.freeze }
      end

      def record_confirmed_outcome(input_frame:, identity:, conversation_id:, context_key:, generation:)
        report = input_frame.metadata[:cognitive_outcome]
        return nil unless report.is_a?(Hash)
        unless identity && input_frame.human_direct? && report[:confirmation].to_s == 'human_observed'
          return { recorded: false, reason: :unconfirmed_outcome }
        end
        return { recorded: false, reason: :outcome_registry_unavailable } unless @registry
        return { recorded: false, reason: :ambiguous_outcome } if [report[:prediction_id],
                                                                   report[:intention_id]].compact.size != 1

        @registry.record_outcome(
          identity: identity, exchange_id: report[:source_exchange_id], conversation_id: conversation_id,
          context_key: context_key, generation: generation,
          prediction_id: report[:prediction_id], intention_id: report[:intention_id],
          outcome: report[:outcome], verified: true,
          actual: { source: :human_confirmation, observed_outcome: report[:actual], report_id: input_frame.id }
        )
      end

      def applied_sources_for_receipt(receipt:)
        behavior_ids = Array(receipt[:behavioral_synapse_ids]).map(&:to_s)
        trace_ids = Array(receipt[:trace_ids]).map(&:to_s)
        adjustment_ids = Array(receipt[:adjustment_ids]).map(&:to_s)
        selected = receipt[:selected] || {}
        adjustments = Array(selected[:adjustments]).select do |adjustment|
          adjustment_ids.include?(adjustment[:adjustment_id].to_s)
        end
        # Count the content of a rendered prompt once.
        prompts, decisions = adjustments.partition { |adjustment| adjustment[:field].to_s == 'system_prompt' }
        sources = Array(selected[:sources]).select do |source|
          case source[:type].to_s
          when 'synapse' then behavior_ids.include?(source[:source_id].to_s)
          when 'trace' then trace_ids.include?(source[:source_id].to_s)
          when 'preference' then prompts.any?
          end
        end
        sources + decisions
      end

      def drain_partner_observations(identity:, conversation_id:, exchange_id:)
        selected = nil
        @partner_observations.update do |rows|
          selected, remaining = rows.partition do |observation|
            observation[:identity].to_s == identity.to_s &&
              observation[:conversation_id].to_s == conversation_id.to_s &&
              observation[:observed_exchange_id].to_s == exchange_id.to_s
          end
          remaining.freeze
        end
        selected
      end

      def begin_heartbeat
        @operations.update do |state|
          return false unless state.phase == :running && @started && !@shutting_down

          state.with(active: state.active + 1)
        end
      end

      def finish_heartbeat
        current = @operations.update do |state|
          remaining = state.active - 1
          phase = remaining.zero? && state.phase == :deferred ? :finalizing : state.phase
          state.with(active: remaining, phase: phase)
        end
        return unless current.active.zero?

        current.drained&.set
        finalize_shutdown if current.phase == :finalizing
      end

      def wait_for_active_heartbeats
        shutdown = Legion::Settings[:gaia][:shutdown]
        deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + shutdown[:heartbeat_wait_timeout]
        while (state = @operations.get).active.positive?
          remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          break unless remaining.positive?

          log.info("Legion::Gaia waiting for active work count=#{state.active}")
          state.drained.wait([remaining, shutdown[:heartbeat_wait_log_interval]].min)
        end
        pending = @operations.get.active
        log.warn("Legion::Gaia shutdown still draining #{pending} active operations") if pending.positive?
      end

      def quiescing_phase_handlers(phase_handlers)
        return phase_handlers unless phase_handlers.is_a?(Hash)
        return @quiescing_phase_handlers_cache[:wrapped] if cached_quiescing_handlers?(phase_handlers)

        wrapped = phase_handlers.transform_values do |handler|
          next handler unless handler.respond_to?(:call)

          lambda do |*args, **kwargs, &block|
            if shutting_down?
              { status: :skipped, reason: :gaia_shutting_down }
            else
              handler.call(*args, **kwargs, &block)
            end
          end
        end

        @quiescing_phase_handlers_cache = { source: phase_handlers, wrapped: wrapped }
        wrapped
      end

      def cached_quiescing_handlers?(phase_handlers)
        cache = @quiescing_phase_handlers_cache
        cache.is_a?(Hash) && cache[:source].equal?(phase_handlers)
      end

      def register_routes
        # The optional LegionIO API host can load middleware before its
        # route registry. The host also registers GAIA after that stage.
        return unless defined?(Legion::API.register_library_routes)

        Legion::API.register_library_routes('gaia', Legion::Gaia::Routes)
        log.debug('Legion::Gaia routes registered with API')
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.register_routes')
      end

      # A router does not inherit an agent's identity, cached policy failures,
      # registered tracker instances or pending private responses on reload.
      def reset_runtime_trackers
        Legion::Gaia::BondRegistry.reset!
        Legion::Gaia::BehavioralSynapse.reset!
        Legion::Gaia::AuditObserver.instance.reset!
        Legion::Gaia::VisibleGrowth.reset!
        Legion::Gaia::TrackerPersistence.reset!
        Legion::Gaia::ResponseAttribution.reset!
      end

      def boot_agent
        @snapshot_generation = Object.new.freeze
        @tick_unavailable_warned = false
        @partner_observations = Concurrent::AtomicReference.new([].freeze)
        @next_absence_scan = nil
        @absence_cursor = 0
        @absence_idle_passes = 0
        @tick_history = Legion::Gaia::TickHistory.new
        @tick_count = 0
        @started_at = Time.now.utc
        @sensory_buffer = Legion::Gaia::SensoryBuffer.new
        @registry = Legion::Gaia::Registry.instance
        @registry.reset!
        @registry.discover
        boot_channels
        @calibration_runners = Concurrent::Map.new
        @pipeline_observations = Concurrent::AtomicReference.new({}.freeze)
        @input_routes = Concurrent::AtomicReference.new({}.freeze)
        @inflight_routes = Concurrent::Map.new
        Legion::Gaia::TrackerPersistence.register_tracker(name: :bonds, tracker: Legion::Gaia::BondTracker,
                                                          tags: Legion::Gaia::BondRegistry::TO_APOLLO_TAGS)
        register_behavioral_synapse_tracker
        Legion::Gaia::TrackerPersistence.register_tracker(name: :responses, tracker: Legion::Gaia::ResponseAttribution,
                                                          tags: Legion::Gaia::ResponseAttribution::TAGS)
        hydrate_from_apollo_local
        boot_agent_bridge
        log.info('Legion::Gaia agent mode boot complete')
      end

      def boot_router
        @started_at = Time.now.utc
        boot_channels
        allowed = Legion::Settings[:gaia][:router][:allowed_worker_ids]
        @router_bridge = Legion::Gaia::Router::RouterBridge.new(
          channel_registry: @channel_registry,
          allowed_worker_ids: allowed, managed: true
        )
        @router_bridge.start
        log.info("Legion::Gaia router mode boot complete allowed_workers=#{allowed.size}")
      end

      def boot_agent_bridge
        worker_id = Legion::Settings[:gaia][:router][:worker_id]
        return unless worker_id

        @agent_bridge = Legion::Gaia::Router::AgentBridge.new(worker_id: worker_id, managed: true,
                                                              store: apollo_local_store)
        @agent_bridge.start
        log.info('Legion::Gaia agent bridge booted')
      end

      def boot_summary
        channels = @channel_registry&.size || 0
        return "#{channels} channels, router active" if router_mode?

        wired = @registry&.wired_count || 0
        loaded = @registry&.loaded_count || 0
        total = @registry&.total_count || 0
        "#{wired} phases wired, #{loaded}/#{total} extensions, #{channels} channels"
      end

      def boot_channels
        @channel_registry = Legion::Gaia::ChannelRegistry.new
        @session_store = Legion::Gaia::SessionStore.new(ttl: Legion::Settings[:gaia][:session][:ttl])

        renderer = Legion::Gaia::ChannelAwareRenderer.new
        @notification_gate = Legion::Gaia::NotificationGate.new
        @output_router = Legion::Gaia::OutputRouter.new(channel_registry: @channel_registry, renderer: renderer,
                                                        notification_gate: @notification_gate, &method(:current_reply?))

        Legion::Gaia::ChannelAdapter.adapter_classes.each do |klass|
          factory = klass.method(:from_settings)
          adapter = if Legion::Gaia::ChannelAdapter.keyword_argument?(callable: factory, name: :settings)
                      factory.call(settings: Legion::Settings[:gaia])
                    else
                      factory.call(Legion::Settings[:gaia])
                    end
          next unless adapter

          adapter.start
          @channel_registry.register(adapter: adapter)
          log.info("Legion::Gaia registered channel adapter=#{adapter.channel_id}")
        end
      end

      def base_status
        ttl = Legion::Settings[:gaia][:session][:ttl]
        status = {
          started: true,
          mode: @mode,
          buffer_depth: @sensory_buffer&.size || 0,
          active_channels: @channel_registry&.active_channels || [],
          sessions: @session_store&.size || 0,
          tick_count: @tick_count || 0,
          tick_mode: tick_mode_from_host,
          sensory_buffer: {
            depth: @sensory_buffer&.size || 0,
            max_capacity: Legion::Settings[:gaia][:tick][:signal_capacity]
          },
          sessions_detail: {
            active_count: @session_store&.size || 0,
            ttl: ttl
          },
          notification_gate: notification_gate_status,
          uptime_seconds: @started_at ? (Time.now.utc - @started_at).to_i : nil
        }
        status.merge!(registry_status) unless router_mode?
        status
      end

      def notification_gate_status
        return { schedule: nil, presence: nil, behavioral: nil } unless @notification_gate

        @notification_gate.status
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.notification_gate_status')
        { schedule: nil, presence: nil, behavioral: nil }
      end

      def tick_mode_from_host
        tick_host = @registry&.tick_host
        return :dormant unless tick_host

        last = tick_host.last_tick_result
        last.is_a?(Hash) ? (last[:mode] || :active) : :dormant
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.tick_mode_from_host')
        :dormant
      end

      def router_status
        result = {}
        result[:router_routes] = @router_bridge.worker_routing.size if @router_bridge
        result[:agent_bridge] = @agent_bridge&.started? || false if @agent_bridge
        result
      end

      def registry_status
        return {} unless @registry

        {
          extensions_loaded: @registry.loaded_count,
          extensions_total: @registry.total_count,
          wired_phases: @registry.wired_count,
          phase_list: @registry.phase_list
        }
      end

      def channel_identity(input_frame)
        ctx = input_frame.auth_context || {}
        ctx[:channel_identity] || ctx[:user_id] || ctx[:identity]
      end

      def identity_lifecycle_blocked?(identity:)
        return false unless Legion::Gaia::BondRegistry.blocked?(identity: identity)

        log.warn('[gaia] private state unavailable for this identity')
        true
      end

      def observe_interlocutor(input_frame, identity, conversation_id:, exchange_id:, lesson: nil)
        identity_str = identity.to_s
        return unless lesson&.fetch(:recorded, false) == true && input_frame.human_direct?
        return if identity_lifecycle_blocked?(identity: identity_str)

        bond = Legion::Gaia::BondRegistry.observe_committed!(
          identity: identity_str, event_id: lesson[:event_id], generation: lesson[:generation],
          channel_id: input_frame.channel_id, channel_identity: channel_identity(input_frame)
        )
        unless bond
          return { stored: false, durable: false, pending: lesson[:trace_status] == :pending,
                   reason: :projection_unavailable }
        end

        observation = interlocutor_observation(input_frame: input_frame, identity: identity_str,
                                               conversation_id: conversation_id, exchange_id: exchange_id)
        observation.merge!(context_key: lesson[:scope], reaction: lesson[:reaction], event_id: lesson[:event_id],
                           generation: lesson[:generation], target_domains: lesson[:target_domains])
        limit = Legion::Settings[:gaia][:tick][:signal_capacity]
        @partner_observations.update do |rows|
          (rows + [observation]).last(limit).freeze
        end
        run_partner_deep_learning(
          identity_str,
          observation.merge(dialogue_scope: lesson[:dialogue_scope], trace_status: lesson[:trace_status],
                            clarification_answered: lesson[:clarification_answered],
                            host_reply: input_frame.metadata[:cold_human] == true,
                            assistant_echo: lesson[:assistant_echo])
        )
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.observe_interlocutor')
        { stored: false, durable: false, pending: lesson[:trace_status] == :pending, reason: :storage_unavailable }
      end

      def interlocutor_observation(input_frame:, identity:, conversation_id:, exchange_id:)
        metadata = input_frame.metadata
        auth = input_frame.auth_context || {}
        {
          identity: identity, bond_role: Legion::Gaia::BondRegistry.bond(identity: identity),
          channel: input_frame.channel_id, content_type: input_frame.content_type,
          content: input_frame.content.to_s, content_length: input_frame.content.to_s.length,
          direct_address: metadata[:direct_address] == true, timestamp: input_frame.received_at,
          conversation_id: conversation_id, feedback_id: input_frame.id,
          observed_exchange_id: exchange_id, exchange_id: metadata[:response_exchange_id],
          advisory_id: metadata[:advisory_id], in_reply_to: metadata[:in_reply_to],
          corrected_constraint: Legion::Gaia::Correction.constraint(value: metadata[:corrected_constraint]),
          domain: Legion::Gaia::Correction.label(value: metadata[:domain]), context_key: 'global',
          identity_principal_id: input_frame.resolved_principal_id, identity_canonical_name: auth[:canonical_name],
          identity_id: auth[:identity]&.to_s
        }
      end

      def record_interaction_trace(observation)
        status = observation[:trace_status]
        return { stored: true, durable: true, pending: false } if status == :stored
        return { stored: false, durable: false, pending: false, reason: status } unless status == :pending

        # Its own heartbeat has not run yet. A previous exchange's affect
        # cannot stand in for a measurement of this contact.
        mind&.commit_contact_trace(
          identity: observation[:identity], context_key: observation[:context_key], bond_role: observation[:bond_role],
          conversation_id: observation[:conversation_id], exchange_id: observation[:observed_exchange_id]
        ) || { stored: false, durable: false, pending: true, reason: :unavailable }
      end

      def apollo_local_store
        return nil unless Legion::Apollo::Local.started?

        Legion::Apollo::Local
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.apollo_local_store')
        nil
      end

      def evaluate_calibration(observation)
        if observation[:assistant_echo] && !observation[:corrected_constraint]
          return { graded: false, reason: :assistant_echo }
        end

        identity = observation[:identity]
        recover_feedback(identity: identity)
        scope = nil
        feedback = Legion::Extensions::Agentic::Social::Calibration.feedback(
          content: observation[:content], content_type: observation[:content_type]
        ) { |judgment| scope = judgment }
        if feedback == :neutral && !observation[:corrected_constraint] && !observation[:reaction]
          return { graded: false, reason: :neutral }
        end
        unless observation.values_at(:advisory_id, :exchange_id, :in_reply_to).any? { |ref| !ref.to_s.empty? }
          return { graded: false, reason: :missing_correlation }
        end

        observation = observation.merge(explicit_feedback: feedback, feedback_scope: scope)
        store = apollo_local_store
        claim = Legion::Gaia::ResponseAttribution.claim_feedback(
          identity: identity, observation: observation, store: store
        ) do |receipt, sequence|
          feedback_plan(receipt: receipt, sequence: sequence, observation: observation)
        end
        return claim unless claim[:claimed]

        receipt = claim.fetch(:receipt)
        dispatch_claimed_feedback(receipt: receipt, store: store)
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.evaluate_calibration')
        { graded: false, reason: :calibration_failed }
      end

      # One preference in a system prompt does not make a response-level
      # acknowledgment a judgment of that preference. Require its domain.
      def calibration_targets(receipt, observation)
        sources = applied_sources_for_receipt(receipt: receipt)
        correction = observation[:corrected_constraint] && observation[:domain]
        domains = correction ? [correction.to_s] : Array(observation[:target_domains]).map(&:to_s)
        sources = sources.select { |source| domains.include?(source[:domain].to_s) } if correction
        return sources if single_review?(sources:, correction:, observation:)

        sources.select do |source|
          preference = source[:type].to_s == 'preference' || source[:field].to_s == 'working_preference'
          preference && domains.include?(source[:domain].to_s)
        end
      end

      def single_review?(sources:, correction:, observation:, **)
        return false unless sources.one? && %w[synapse trace].include?(sources.first[:type].to_s)

        correction || observation[:feedback_scope] == :usefulness
      end

      def calibration_outcome(reaction_score)
        behavior = Legion::Settings[:gaia][:behavior]
        if reaction_score >= behavior[:success_threshold]
          :success
        elsif reaction_score <= behavior[:failure_threshold]
          :failure
        end
      end

      def run_partner_deep_learning(identity_str, observation)
        trace = record_interaction_trace(observation)
        feedback = evaluate_calibration(observation) unless observation[:clarification_answered]
        update_preference_profile(identity_str, observation)
        if feedback&.dig(:reason) == :missing_reply_comparison
          return trace.merge(feedback_reason: :missing_reply_comparison)
        end

        feedback&.dig(:feedback_recorded) ? trace.merge(feedback_recorded: true) : trace
      end

      def update_preference_profile(identity_str, observation)
        Legion::Extensions::Mesh::Helpers::PreferenceProfile.update_from_observation(
          owner_id: identity_str, agent_id: @agent_id,
          signals: observation.slice(:observed_exchange_id, :channel, :direct_address)
        )
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.update_preference_profile')
      end

      def record_correction_trace(identity:, applied:)
        runner = @registry&.runner_instances_for(identity: identity)&.dig(:Memory_Traces)
        return { stored: false, reason: :memory_unavailable } unless runner

        plan = applied.fetch(:effects)
        evidence = applied.fetch(:feedback_evidence).except(:corrected_constraint)
        runner.store_trace(
          type: :episodic, identity: identity, agent_id: @agent_id, receipt_id: plan[:id],
          content_payload: evidence.merge(identity: identity, channel: plan[:channel], generation: plan[:generation],
                                          content_type: plan[:content_type]),
          domain_tags: ['correction', "partner:#{identity}"], origin: :direct_experience,
          emotional_valence: -0.5, emotional_intensity: 0.6, confidence: 0.9
        )
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.record_correction_trace')
        { stored: false, reason: :correction_failed }
      end

      # Empty ticks supply no evidence. The timer only bounds how often the
      # existing private store may be consulted, including after a restart.
      def check_partner_absence(handlers:, now: Time.now.utc, anonymous: true, **)
        policy = Legion::Settings[:gaia][:absence]
        return unless policy[:enabled] == true && policy[:pattern_cache_ttl].positive?
        return unless @persistence_ready && mind && handlers.key?(:partner_reflection)

        return unless absence_scan_due?(policy: policy, anonymous: anonymous, now: now)
        return unless @notification_gate && !@notification_gate.schedule_evaluator.quiet?(at: now)

        owners = Legion::Gaia::BondRegistry.all_bonds
        limit = Legion::Settings[:gaia][:tick][:signal_capacity]
        batch = owners.rotate(@absence_cursor).first(limit)
        @absence_cursor = (@absence_cursor + batch.size) % owners.size unless owners.empty?
        batch.sum do |bond|
          identity = bond[:identity]
          result = with_mind(identity, { candidates: 0 }, :learn) do |active|
            allowed = -> { contact_review_allowed?(identity: identity, now: now) }
            active.review_contact_gaps(identity: identity, now: now, authorized: allowed)
          end
          result[:candidates]
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.check_partner_absence')
        nil
      end

      def absence_scan_due?(policy:, anonymous:, now:, **)
        # Legacy missed_checks delays a scan only. No number of passes
        # can replace a person's observed intervals or overcome a veto.
        delay = policy[:missed_checks]
        if delay
          return false unless anonymous

          @absence_idle_passes += 1
          return false if @absence_idle_passes < delay
        end
        return false if @next_absence_scan && now < @next_absence_scan

        @absence_idle_passes = 0
        @next_absence_scan = now + policy[:pattern_cache_ttl]
        true
      end

      def contact_review_allowed?(identity:, now:, **)
        started? && !shutting_down? && @persistence_ready && mind &&
          Legion::Settings[:gaia][:absence][:enabled] == true &&
          !identity_lifecycle_blocked?(identity: identity) && private_capability?(capability: :read) &&
          private_capability?(capability: :learn) && private_capability?(capability: :pursue) &&
          @notification_gate && !@notification_gate.schedule_evaluator.quiet?(at: now)
      end

      def feed_notification_gate(result)
        return unless @notification_gate && result.is_a?(Hash) && result[:results]

        if (valence = result.dig(:results, :emotional_evaluation, :valence))
          arousal = compute_arousal(valence)
          @notification_gate.update_behavioral(arousal: arousal) if arousal
          log.debug("[gaia] notification gate behavioral update arousal=#{arousal.round(2)}") if arousal
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.feed_notification_gate')
      end

      def compute_arousal(valence)
        return nil unless valence.is_a?(Hash)

        urgency = valence[:urgency].to_f
        novelty = valence[:novelty].to_f
        importance = valence[:importance].to_f
        ((urgency + novelty + importance) / 3.0).clamp(0.0, 1.0)
      end

      def maybe_flush_trackers
        store = apollo_local_store
        hydrate_from_apollo_local if store && Legion::Gaia::TrackerPersistence.hydration_due?
        return unless @persistence_ready && Legion::Gaia::TrackerPersistence.should_flush?

        Legion::Gaia::TrackerPersistence.flush_dirty(store: store)
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.maybe_flush_trackers')
      end

      def flush_trackers_on_shutdown
        store = apollo_local_store
        return false unless store && Legion::Gaia::TrackerPersistence.flush_all(store: store)

        # An acknowledgement only covers the revision that was written.
        # Calibration has no revision and intentionally always reports dirty.
        Legion::Gaia::TrackerPersistence.registered_trackers.each_value.none? do |entry|
          tracker = entry.fetch(:tracker)
          !tracker.dirty_revision.nil? && tracker.dirty?
        end
      end

      def register_behavioral_synapse_tracker
        Legion::Gaia::TrackerPersistence.register_tracker(
          name: :behavioral_synapse,
          tracker: Legion::Gaia::BehavioralSynapse::Tracker.new,
          tags: Legion::Gaia::BehavioralSynapse::TO_APOLLO_TAGS
        )
      end

      def hydrate_from_apollo_local
        store = apollo_local_store
        @persistence_ready = Legion::Gaia::TrackerPersistence.hydrate_all(store: store)
        return false unless @persistence_ready

        Legion::Gaia::DeathProtocol.resume_pending(store: store)
        # Initial boot refreshes after setting @started. A late Apollo
        # recovery must establish the same verified owner bindings.
        refresh_bootstrap if started?
        log.info('Legion::Gaia restored live private state and lifecycle barriers')
        true
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.hydrate_from_apollo_local')
        @persistence_ready = false
      end

      def log_cognitive_markers(result, signals:, observations:)
        return unless result.is_a?(Hash) && result[:results].is_a?(Hash)

        if signals.empty? && result[:results].each_key.all? { |phase| phase == :memory_consolidation }
          log.debug { cognition_summary(result: result, signals: signals, observations: observations) }
        else
          log.info { cognition_summary(result: result, signals: signals, observations: observations) }
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.log_cognitive_markers')
      end

      def cognition_summary(result:, signals:, observations:, **)
        results = result[:results]
        tick_number = result[:tick_number]
        parts = cognitive_marker_base_parts(signals, Array(observations), result)

        append_memory_markers(parts, results[:memory_retrieval], tick_number, signals)
        append_knowledge_markers(parts, results[:knowledge_retrieval], tick_number)
        append_working_memory_markers(parts, results[:working_memory_integration])
        append_reflection_markers(parts, results[:post_tick_reflection])
        append_action_markers(parts, results[:action_selection], tick_number)

        "[gaia] cognition tick=#{tick_number} #{parts.join(' ')}"
      end

      def cognitive_marker_base_parts(signals, observations, result)
        results = result[:results]
        parts = []
        parts << "conversation_id=#{result[:conversation_id]}" if result[:conversation_id]
        parts << "exchange_id=#{result[:exchange_id]}" if result[:exchange_id]
        parts << "mode=#{result[:mode]}" if result[:mode]
        parts << "phases=#{results.keys.join(',')}" if results.any?
        parts << "signals=#{signals.size}" if signals.any?
        parts << 'idle=true' if signals.empty?

        partner_count = observations.count { |observation| observation[:bond_role] == :partner }
        parts << "partner_observations=#{partner_count}" if partner_count.positive?
        parts << "signal=#{summarize_signals(signals)}" if signals.any?
        parts
      end

      def append_memory_markers(parts, memory, tick_number, signals)
        return unless signals.any? && memory.is_a?(Hash)

        memory_count = memory[:count].to_i
        return unless memory_count.positive?

        parts << "memory=#{memory_count}"
        append_memory_trace_marker(parts, memory)
        log.info("[gaia] memory tick=#{tick_number} #{summarize_memory_hits(memory)}")
      end

      def append_memory_trace_marker(parts, memory)
        top_trace = Array(memory[:traces]).first
        return unless top_trace.is_a?(Hash) && top_trace[:trace_id]

        parts << "trace=#{top_trace[:trace_type]}:#{top_trace[:trace_id].to_s[0, 8]}"
      end

      def append_knowledge_markers(parts, knowledge, tick_number)
        knowledge_count = knowledge_hit_count(knowledge)
        return unless knowledge_count.positive?

        parts << "knowledge=#{knowledge_count}"
        log.info("[gaia] knowledge tick=#{tick_number} #{summarize_knowledge_hits(knowledge)}")
      end

      def knowledge_hit_count(knowledge)
        return 0 unless knowledge.is_a?(Hash)

        count = knowledge[:count].to_i
        return count unless count.zero? && knowledge[:entries].is_a?(Array)

        Array(knowledge[:entries]).size
      end

      def append_working_memory_markers(parts, working)
        return unless working.is_a?(Hash)

        wonders_created = working[:wonders_created].to_i
        parts << "wonders+#{wonders_created}" if wonders_created.positive?

        curiosity = working[:curiosity_intensity]
        parts << "curiosity=#{curiosity.round(2)}" if curiosity.is_a?(Numeric)

        active_wonders = active_wonder_count(working)
        parts << "active_wonders=#{active_wonders}" if active_wonders.to_i.positive?
        append_top_wonder_marker(parts, working, active_wonders)
      end

      def active_wonder_count(working)
        working[:active_count] || working[:active_wonders] || working[:open_wonders]
      end

      def append_top_wonder_marker(parts, working, active_wonders)
        return unless active_wonders.to_i.positive?

        top_wonder = Array(working[:top_wonders]).first
        return unless top_wonder.is_a?(Hash)

        question = top_wonder[:question]
        return unless question.is_a?(String) && !question.empty?

        parts << "wonder=#{truncate_text(question, 48).inspect}"
      end

      def append_reflection_markers(parts, reflection)
        return unless reflection.is_a?(Hash)

        generated = reflection[:reflections_generated].to_i
        parts << "reflections+#{generated}" if generated.positive?

        health = reflection[:cognitive_health]
        parts << "health=#{health}" if health.is_a?(Numeric)

        append_first_reflection_marker(parts, reflection, generated)
      end

      def append_first_reflection_marker(parts, reflection, generated)
        return unless generated.positive?

        first_reflection = Array(reflection[:new_reflections]).first
        return unless first_reflection.is_a?(Hash)

        category = first_reflection[:category]
        observation = first_reflection[:observation]
        parts << "reflection=#{category}:#{truncate_text(observation, 48).inspect}"
      end

      def count_marker_value(value)
        return value.size if value.is_a?(Array)
        return 0 unless value.is_a?(Numeric) || value.is_a?(String)

        value.to_i
      end

      def append_action_markers(parts, action, tick_number)
        return unless action.is_a?(Hash)

        new_intentions = count_marker_value(action[:new_intentions])
        parts << "intentions+#{new_intentions}" if new_intentions.positive?
        if count_marker_value(action[:active_intentions]).positive?
          parts << "active_intentions=#{count_marker_value(action[:active_intentions])}"
        end
        parts << "drive=#{action[:dominant_drive]}" if action[:dominant_drive]
        append_action_goal_marker(parts, action)

        proactive_reason = action.dig(:proactive_outreach, :trigger, :reason)
        parts << "proactive=#{proactive_reason}" if proactive_reason

        log.info("[gaia] intentions tick=#{tick_number} #{summarize_intentions(action)}")
      end

      def append_action_goal_marker(parts, action)
        goal = action.dig(:current_intention, :goal)
        return unless goal.is_a?(String) && !goal.empty?

        parts << "goal=#{goal.inspect}"
      end

      def summarize_signals(signals)
        Array(signals).first(3).map do |signal|
          next signal.inspect unless signal.is_a?(Hash)

          source = signal[:source_type] || :ambient
          salience = signal[:salience].to_f.round(2)
          text = signal[:value]
          "src=#{source} salience=#{salience} text=#{truncate_text(text, 48).inspect}"
        end.join(' | ')
      end

      def summarize_memory_hits(memory)
        traces = Array(memory[:traces]).first(3)
        "hits=#{traces.map { |trace| summarize_trace_hit(trace) }.join(' ; ')}"
      end

      def summarize_trace_hit(trace)
        return trace.inspect unless trace.is_a?(Hash)

        type = trace[:trace_type] || :unknown
        id = trace[:trace_id].to_s[0, 8]
        strength = trace[:strength]
        payload = trace[:content_payload]
        content = payload.is_a?(Hash) ? payload[:interaction_type] || payload[:channel] : payload
        summary = truncate_text(content, 24)
        "type=#{type} id=#{id} strength=#{strength&.round(2)} content=#{summary.inspect}"
      end

      def summarize_knowledge_hits(knowledge)
        entries = Array(knowledge[:entries] || knowledge[:results]).first(3)
        "hits=#{entries.map { |entry| summarize_knowledge_entry(entry) }.join(' ; ')}"
      end

      def summarize_knowledge_entry(entry)
        return entry.inspect unless entry.is_a?(Hash)

        confidence = entry[:confidence] || entry[:score]
        tags = Array(entry[:tags]).first(2).join(',')
        content = entry[:content] || entry[:text] || entry[:summary] || entry[:title]
        "confidence=#{confidence&.round(2)} tags=#{tags.inspect} content=#{truncate_text(content, 32).inspect}"
      end

      def summarize_intentions(action)
        current = action[:current_intention]
        active = action[:active_intentions]
        goal = current.is_a?(Hash) ? current[:goal] : nil
        drive = current.is_a?(Hash) ? current[:drive] : action[:dominant_drive]
        "active=#{active} drive=#{drive} goal=#{truncate_text(goal, 48).inspect}"
      end

      def truncate_text(value, limit)
        return value unless value.is_a?(String)
        return value.strip.gsub(/\s+/, ' ') if value.bytesize <= limit

        # A gap between visible characters contributes one space. Stop at the
        # first overflow, without copying the remaining text or whitespace.
        preview = String.new(encoding: value.encoding)
        previous_end = nil
        value.scan(/\S/) do |character|
          start, finish = Regexp.last_match.byteoffset(0)
          preview << ' ' if previous_end && start > previous_end
          preview << character
          return "#{preview[0, limit]}..." if preview.length > limit

          previous_end = finish
        end
        preview
      end
    end
  end
end

Legion::Settings.on_reload do |changes|
  next unless changes.keys.any? { |key| key == 'gaia' || key.start_with?('gaia.') }

  Legion::Gaia::Settings.normalize!(values: Legion::Settings[:gaia])
  Legion::Settings[:gaia][:connected] = Legion::Gaia.started?
end
