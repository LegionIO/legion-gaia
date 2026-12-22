# frozen_string_literal: true

require 'legion/json'
require 'legion/logging'
require 'legion/logging/helper'
require 'legion/apollo/local'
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

module Legion
  module Gaia # rubocop:disable Metrics/ModuleLength
    class << self # rubocop:disable Metrics/ClassLength
      include Legion::Logging::Helper
      include Legion::Gaia::TeamsAuth
      include Legion::Gaia::Mind::Interface
      include Legion::Gaia::Mind::DreamJobs
      include Legion::Gaia::Mind::Bootstrap
      include Legion::Gaia::FeedbackRecovery

      attr_reader :sensory_buffer, :registry, :channel_registry, :output_router, :session_store,
                  :router_bridge, :agent_bridge, :last_valences, :partner_observations,
                  :tick_history, :tick_count

      # The host admits trusted in-process callbacks and explicit owner
      # routes. Generic dispatch must not expose operator-only file approval.
      def remote_invocable?(**) = false

      def proactive_dispatcher(**)
        @proactive_dispatcher ||= Legion::Gaia::ProactiveDispatcher.new
      end

      def advise(conversation_id:, caller:, messages: [], exchange_id: nil, context_key: nil, **)
        Legion::Gaia::Advisory.advise(conversation_id: conversation_id, messages: messages, caller: caller,
                                      exchange_id: exchange_id, context_key: context_key)
      end

      def boot(mode: nil, agent_id: nil, **)
        Legion::Gaia::Settings.normalize!(values: Legion::Settings[:gaia])
        agent_id = configured_agent_id(agent_id)
        validate_agent!(agent_id)
        return status if started?
        return { started: false, reason: :shutting_down } if heartbeat_mutex.synchronize { @shutdown_pending }

        @mode = mode || (Legion::Settings[:gaia][:router][:mode] ? :router : :agent)
        @shutting_down = false
        @active_heartbeats = 0
        @quiescing_phase_handlers_cache = nil
        log.info("Legion::Gaia booting mode=#{@mode}")

        reset_runtime_trackers
        if router_mode?
          boot_router
        else
          initialize_mind(agent_id)
          boot_agent
        end

        @started = true
        Legion::Settings[:gaia][:connected] = true
        refresh_bootstrap unless router_mode?
        bind_goal_operations unless router_mode?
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
      def memory_snapshot_scope(**)
        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          return unless started? && !router_mode? && !shutting_down? && @persistence_ready
          return unless @snapshot_generation && Legion::Gaia::Mind::Store.valid_id?(value: @agent_id)
          return unless mind && private_capability?(capability: :learn)
          return unless Legion::Gaia::BondRegistry.lifecycle_ready?

          { agent_id: @agent_id, generation: @snapshot_generation }.freeze
        end
      end

      def shutdown(**)
        log.info('Legion::Gaia shutting down')
        deferred = heartbeat_mutex.synchronize do
          return { stopped: false, quiescing: true } if @shutdown_pending && !@shutdown_retryable

          quiesce_heartbeats
        end
        return { stopped: false, quiescing: true } if deferred

        finalize_shutdown
      end

      def started?(**)
        @started == true
      end

      def shutting_down?(**)
        heartbeat_mutex.synchronize { @shutting_down == true }
      end

      def shutdown_pending?(**)
        heartbeat_mutex.synchronize { @shutdown_pending == true }
      end

      def shutdown_retryable?(**)
        heartbeat_mutex.synchronize { @shutdown_retryable == true }
      end

      def heartbeat(schedule_dream: false, **, &submit)
        return { error: :not_started } unless begin_heartbeat

        begin
          return { error: :router_only } if router_mode?

          Legion::Gaia::Settings.validate!(values: Legion::Settings[:gaia])
          job = nil
          result = tick_execution_mutex.synchronize do
            execute_heartbeat(schedule_dream: schedule_dream == true && !submit.nil?) do |tick, signals|
              job = dream_job(result: tick) || goal_job(result: tick, signals: signals) if submit
            end
          end
          if job
            submission = submit.call(**job) { discard_job(job) }
            accepted = submission && !(submission.is_a?(Hash) && submission[:success] == false)
          end
          try_dispatch_pending if result.is_a?(Hash) && !result[:error] && !shutting_down?
          result
        ensure
          begin
            discard_job(job) if job && !accepted
          ensure
            finish_heartbeat
          end
        end
      end

      # Legion LLM's HTTP routes pass the frame positionally.
      def ingest(frame = nil, input_frame: frame, previous_response: nil, mesh_session: nil, **)
        raise ArgumentError, 'input_frame is required' unless input_frame

        return { ingested: false, learned: false, reason: :not_started } unless started?

        Legion::Gaia::Settings.validate!(values: Legion::Settings[:gaia])
        if mesh_session
          if router_mode? || !@agent_bridge&.current_session?(session: mesh_session)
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

        understand_frame(input_frame, previous_response) do |interpretation|
          commit_input(input_frame: input_frame, interpretation: interpretation, mesh_session: mesh_session)
        end
      end

      def commit_input(input_frame:, interpretation:, mesh_session: nil, **)
        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          return { ingested: false, learned: false, reason: :not_started } unless started?
          return { ingested: false, learned: false, reason: :router_only } if router_mode?

          rejection = mesh_input_rejection(input_frame: input_frame, mesh_session: mesh_session)
          return { ingested: false, learned: false, reason: rejection } if rejection

          identity = input_frame.authenticated_identity
          rejection = input_rejection(input_frame: input_frame, identity: identity)
          return { ingested: false, learned: false, reason: rejection } if rejection

          result = accept_frame(input_frame, identity, interpretation)
          if mesh_session
            @agent_bridge.commit_reply!(input_frame: input_frame, session: mesh_session, accepted: result[:ingested])
          end
          result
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

      # A routed ID stays bound to its original owner through publication.
      # This check and remember_input_route run in the same commit lock.
      def mesh_input_rejection(input_frame:, mesh_session:, **)
        if mesh_session && !@agent_bridge&.staged_input?(input_frame: input_frame, session: mesh_session)
          return :stale_session
        end
        return :duplicate if @agent_bridge && observation_mutex.synchronize { @input_routes.key?(input_frame.id) }

        nil
      end
      private :mesh_input_rejection

      def respond(content:, channel_id:, in_reply_to: nil, session_continuity_id: nil, metadata: {}, **)
        return { delivered: false, reason: :gaia_shutting_down } if shutdown_pending?

        bridge = @agent_bridge
        route = observation_mutex.synchronize { @input_routes&.dig(in_reply_to) }
        if route && route[:channel_id] == channel_id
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

        if bridge
          bridge.publish_output(output_frame: frame)
        else
          @output_router&.route(output_frame: frame) || { delivered: false, reason: :no_router }
        end
      end

      def erase_attribution!(identity:, **)
        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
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
        end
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

      def advisory_current?(advisory_id:, identity:, conversation_id:, exchange_id:, context_key:, agent_id: nil, **)
        return false unless [advisory_id, conversation_id, exchange_id, context_key].all? do |value|
          Legion::Gaia::Mind::Store.valid_id?(value: value)
        end

        result = with_mind(identity, {}) do |active|
          next {} unless private_capability?(capability: :reason) && private_capability?(capability: :learn)
          next {} if agent_id && agent_id != @agent_id
          next {} unless selection_current?(identity: identity, advisory_id: advisory_id)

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
        result[:current] == true
      end

      def record_response_applied(advisory_id:, identity:, applied:, **)
        return { recorded: false, reason: :not_started } unless started?
        return { recorded: false, reason: :contained } unless private_capability?(capability: :read)
        return { recorded: false, reason: :unattributed_identity } if identity.to_s.strip.empty?
        return { recorded: false, reason: :identity_blocked } if identity_lifecycle_blocked?(identity: identity.to_s)

        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          config = Legion::Settings[:gaia]
          return { recorded: false, reason: :learning_paused } if config[:enabled] != true ||
                                                                  config[:learning][:enabled] != true

          unless private_capability?(capability: :reason) && private_capability?(capability: :learn)
            return { recorded: false, reason: :contained }
          end

          reason = stale_delivery_reason(advisory_id: advisory_id, identity: identity, applied: applied)
          return { recorded: false, reason: reason } if reason

          result = Legion::Gaia::ResponseAttribution.record_applied(
            advisory_id: advisory_id, identity: identity, applied: applied, store: apollo_local_store,
            dialogue_scope: dialogue_scope(identity: identity)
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
          context_key: source[:context_key], revision_only: true
        )
        source[:revision] == revision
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

      def tick_result_for(identity:, conversation_id:, context_key: nil, **)
        return nil unless started? && @registry
        return nil unless private_capability?(capability: :read)
        return nil if identity.to_s.strip.empty? || identity_lifecycle_blocked?(identity: identity.to_s)

        generation = partner_scope(identity: identity) if @mind_store
        return if @mind_store && !generation

        @registry.tick_result_for(identity: identity, conversation_id: conversation_id,
                                  context_key: context_key, generation: generation)
      end

      def calibration_runner_for(identity:, create: true, **)
        return nil unless private_capability?(capability: :read)
        return nil if identity.to_s.strip.empty? || identity_lifecycle_blocked?(identity: identity.to_s)

        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          @calibration_runners ||= {}
          return @calibration_runners[identity.to_s] if @calibration_runners.key?(identity.to_s)
          return nil unless create

          registry = Legion::Extensions::Agentic::Social::Calibration::Helpers::CalibrationRegistry.new
          runner = Legion::Extensions::Agentic::Social::Calibration::Client.new(calibration_registry: registry)
          provider = registry.for(identity: identity, agent_id: @agent_id)
          tracker = Legion::Gaia::CalibrationTracker.new(identity: identity, tracker: provider)
          store = apollo_local_store
          return nil unless store && tracker.from_apollo(store: store)

          Legion::Gaia::TrackerPersistence.register_tracker(name: [:calibration, identity.to_s], tracker: tracker,
                                                            tags: %w[bond calibration])
          @calibration_runners[identity.to_s] = runner
        end
      end

      def observe_from_pipeline(caller:, exchange_id:, **)
        return unless started?

        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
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
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.observe_from_pipeline')
        { observed: false, reason: :observation_failed }
      end

      def mark_pipeline_observation(identity:, exchange_id:, kind:, **)
        return false if exchange_id.nil?

        observation_mutex.synchronize do
          @pipeline_observations ||= {}
          @pipeline_observation_order ||= []
          key = [identity.to_s, exchange_id.to_s]
          return false if @pipeline_observations.dig(key, kind)

          @pipeline_observation_order << key unless @pipeline_observations.key?(key)
          (@pipeline_observations[key] ||= {})[kind] = true
          max_size = Legion::Settings[:gaia][:pipeline_observation][:max_tracked]
          excess = @pipeline_observation_order.size - max_size
          excess.times { @pipeline_observations.delete(@pipeline_observation_order.shift) }
          true
        end
      end

      private

      def observation_mutex
        @observation_mutex ||= Mutex.new
      end

      def validate_agent!(requested)
        return if requested.nil?
        unless Legion::Gaia::Mind::Store.valid_id?(value: requested)
          raise Legion::Gaia::InvalidAgentError, 'agent_id must be a stable non-default identifier'
        end
        return if !started? || @agent_id == requested

        raise Legion::Gaia::InvalidAgentError, 'shut down the active GAIA before changing agent_id'
      end

      def accept_frame(frame, identity, interpretation)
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
        elsif identity && !mark_pipeline_observation(identity: identity, exchange_id: exchange_id, kind: :input)
          return { ingested: false, learned: false, reason: :duplicate, session_id: session&.id }
        end

        @session_store.touch(session_id: session.id, channel_id: frame.channel_id) if session
        scope = { conversation_id: conversation_id, exchange_id: exchange_id }
        signal = frame.to_signal.merge(scope, identity: identity)
        submitted = frame.metadata[:submitted_exchange_id]
        signal[:submitted_exchange_id] = submitted if submitted
        details = contact_receipt(frame: frame, identity: identity, scope: scope, lesson: lesson, signal: signal)
        remember_input_route(input_frame: frame, identity: identity, context_key: lesson&.dig(:scope))
        @sensory_buffer.push(signal: signal)
        { ingested: true, learned: !lesson.nil?, status: lesson ? :accepted : :signal_only,
          buffer_depth: @sensory_buffer.size, session_id: session&.id,
          exchange_id: submitted || exchange_id, **details }.compact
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
        details = lesson.slice(:task, :interpreted, :history_scope, :history_changed, :withdrawal)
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
        observation_mutex.synchronize do
          @input_routes&.delete_if { |_id, route| route[:identity] == identity && route[:context_key] == context_key }
          @partner_observations&.reject! do |item|
            item[:identity] == identity && item[:context_key] == context_key
          end
        end
      end

      def tick_execution_mutex
        @tick_execution_mutex ||= Mutex.new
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
        @shutdown_pending = true
        @shutdown_retryable = false
        @deferred_shutdown = nil
        @shutting_down = true
        @started = false
        Legion::Extensions::MindGrowth::Helpers::PhaseAllocator.probe = nil unless router_mode?
        Legion::Extensions::Coldstart::Helpers::Bootstrap.verify_with { nil } unless router_mode?
        Legion::Settings[:gaia][:connected] = false
        @tick_unavailable_warned = false
        wait_for_active_heartbeats
        @deferred_shutdown = @active_heartbeats.to_i.positive?
      ensure
        # An interrupted wait has handed finalization to neither caller nor heartbeat.
        @shutdown_retryable = true if @deferred_shutdown.nil?
      end

      def finalize_shutdown
        complete = false
        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          if @registry && @persistence_ready && !router_mode?
            unless flush_trackers_on_shutdown
              return { stopped: false, quiescing: true, retryable: true, reason: :tracker_flush_failed }
            end

            @persistence_ready = false
          end
          @router_bridge&.stop
          @agent_bridge&.stop
          @notification_gate&.clear
          @proactive_dispatcher&.clear
          @channel_registry&.stop_all
          @registry&.reset!
          reset_runtime_trackers
          clear_runtime_state
          complete = true
        end
        log.info('Legion::Gaia shut down')
        { stopped: true, quiescing: false }
      ensure
        # The final heartbeat can own this step after the shutdown caller has
        # returned. Keep boot blocked until the owner actually finishes.
        heartbeat_mutex.synchronize do
          @deferred_shutdown = false
          @shutdown_pending = !complete
          @shutdown_retryable = !complete
        end
      end

      def clear_runtime_state
        unbind_goal_operations unless router_mode?
        unbind_dream_operations unless router_mode?
        @snapshot_generation = nil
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
        @pipeline_observation_order = nil
        @input_routes = nil
        @tick_history = nil
        @tick_count = nil
        @started_at = nil
        @active_heartbeats = 0
        @quiescing_phase_handlers_cache = nil
      end

      def execute_heartbeat(schedule_dream: false, **, &)
        lock = Legion::Gaia::TrackerPersistence.write_lock
        tick = lock.synchronize do
          prepared = prepare_heartbeat
          return prepared if prepared[:error]
          return run_heartbeat(**prepared, &) unless prepared[:context][:dream]

          schedule_dream!(dream: prepared[:context][:dream]) if schedule_dream
          prepared
        end
        # Standalone callers can narrate synchronously outside the tracker
        # monitor. The scheduled Tick defers that step to its Language job.
        run_heartbeat(**tick, &)
      end

      def prepare_heartbeat(**)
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
          context = idle_context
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

      def idle_context(**)
        return unless mind && @persistence_ready && Legion::Settings[:gaia][:learning][:prepare_on_idle]

        idle = @registry.next_idle_context
        idle_context_for(idle: idle)
      end

      def idle_context_for(idle:, **)
        return unless idle && !identity_lifecycle_blocked?(identity: idle[:identity])
        return if dream_in_flight?(identity: idle[:identity], context_key: idle[:context_key])

        mind.reconsider_owner(**idle.slice(:identity, :context_key)) if !@goal_wake && goal_access?
        context = idle.slice(:identity, :context_key).merge(conversation_id: nil, exchange_id: nil,
                                                            partner_observations: [])
        context[:dream] = idle_dream(**idle) if idle[:mode] == :dormant_active
        context
      end

      def run_heartbeat(host:, handlers:, signals:, context:, **)
        receipt = nil
        operation_id = nil
        result = host.execute_tick(signals: signals, phase_handlers: quiescing_phase_handlers(handlers), **context)
        return result unless result.is_a?(Hash)

        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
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
        end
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

        disposition = :deferred
        dream[:record]&.call do |entry|
          next false unless entry[:success] && entry[:scope] == [context[:identity], dream[:scope]]

          accepted = host.acknowledge_dream(tick_number: tick) do |clock|
            saved = save_dream(context: context, clock: clock, entry: entry)
            disposition = saved[:reason] == :storage_unavailable ? :failed : :stale
            saved[:recorded] == true
          end
          disposition = :reviewed if accepted[:success] == true
          accepted[:success] == true
        end
        disposition
      end

      def save_dream(context:, clock:, entry:)
        dream = context.fetch(:dream)
        owner = context.fetch(:identity)
        with_mind(owner, { recorded: false }, :learn) do |active|
          next { recorded: false } if @sensory_buffer.pending_identities.include?(owner)
          next { recorded: false } unless understand? && current_policy?(dream)

          pursue = dream[:policy] && work_policy_revision == dream[:policy]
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
            active.attention_evidence(identity: identity, signals: signals,
                                      observation: context[:partner_observations].first)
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
          unless scope[:identity]
            log_cognitive_markers(result, signals: signals,
                                          observations: context[:partner_observations])
          end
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

      # Only completed replies reach this step, outside the personal writer
      # and Tick mutex. Manual reviews cannot drain replies.
      def try_dispatch_pending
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
        observation_mutex.synchronize do
          @input_routes ||= {}
          @input_routes[input_frame.id] = {
            identity: identity, channel_id: input_frame.channel_id, context_key: context_key,
            metadata: route.transform_values { |value| value.is_a?(String) ? value.dup.freeze : value }.freeze
          }
          (@input_routes.size - limit).times { @input_routes.shift }
        end
      end

      def current_reply?(output_frame:, **)
        return false unless started? && !shutdown_pending?

        identity = output_frame.metadata[:identity]
        return false if identity && !advisory_access?(identity: identity)
        return true unless output_frame.in_reply_to

        route = observation_mutex.synchronize { @input_routes&.dig(output_frame.in_reply_to) }
        return false unless route && route[:identity] == identity && route[:channel_id] == output_frame.channel_id

        expected = route[:context_key]
        return false if expected && output_frame.metadata.fetch(:context_key, 'global') != expected

        fields = %i[conversation_id tenant_id team_id user_id slack_channel slack_thread_ts]
        route[:metadata].values_at(*fields) == output_frame.metadata.values_at(*fields)
      end

      def clear_identity_context(identity:)
        observation_mutex.synchronize do
          @partner_observations&.reject! { |item| item[:identity].to_s == identity }
          @input_routes&.delete_if { |_id, route| route[:identity].to_s == identity }
          @pipeline_observations&.delete_if { |(owner, _exchange), _value| owner == identity }
          @pipeline_observation_order&.reject! { |owner, _exchange| owner == identity }
        end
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
        observation_mutex.synchronize do
          selected, remaining = Array(@partner_observations).partition do |observation|
            observation[:identity].to_s == identity.to_s &&
              observation[:conversation_id].to_s == conversation_id.to_s &&
              observation[:observed_exchange_id].to_s == exchange_id.to_s
          end
          @partner_observations = remaining
          selected
        end
      end

      def heartbeat_mutex
        @heartbeat_mutex ||= Mutex.new
      end

      def heartbeat_condition
        @heartbeat_condition ||= ConditionVariable.new
      end

      def begin_heartbeat
        heartbeat_mutex.synchronize do
          return false unless @started == true && @shutting_down != true

          @active_heartbeats = (@active_heartbeats || 0) + 1
          true
        end
      end

      def finish_heartbeat
        finalize = heartbeat_mutex.synchronize do
          @active_heartbeats = [@active_heartbeats.to_i - 1, 0].max
          heartbeat_condition.broadcast if @active_heartbeats.zero?
          @deferred_shutdown && @active_heartbeats.zero?
        end
        finalize_shutdown if finalize
      end

      def wait_for_active_heartbeats
        shutdown = Legion::Settings[:gaia][:shutdown]
        deadline = Time.now + shutdown[:heartbeat_wait_timeout]
        next_log_at = Time.now

        while @active_heartbeats.to_i.positive?
          now = Time.now
          break if now >= deadline

          if now >= next_log_at
            log.info("Legion::Gaia waiting for active heartbeats count=#{@active_heartbeats}")
            next_log_at = now + shutdown[:heartbeat_wait_log_interval]
          end

          heartbeat_condition.wait(heartbeat_mutex, [deadline - now, 0.1].min)
        end

        return unless @active_heartbeats.to_i.positive?

        log.warn(
          'Legion::Gaia shutdown heartbeat wait timed out ' \
          "active_heartbeats=#{@active_heartbeats} timeout_s=#{shutdown[:heartbeat_wait_timeout]}"
        )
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
        @partner_observations = []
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
        @calibration_runners = {}
        @pipeline_observations = {}
        @pipeline_observation_order = []
        @input_routes = {}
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

        @agent_bridge = Legion::Gaia::Router::AgentBridge.new(worker_id: worker_id, managed: true)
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
          adapter = klass.from_settings(settings: Legion::Settings[:gaia])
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
        observation_mutex.synchronize do
          (@partner_observations ||= []) << observation
          @partner_observations.shift(@partner_observations.size - limit) if @partner_observations.size > limit
        end
        run_partner_deep_learning(
          identity_str,
          observation.merge(dialogue_scope: lesson[:dialogue_scope], trace_status: lesson[:trace_status],
                            clarification_answered: lesson[:clarification_answered])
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
        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          identity = observation[:identity]
          recover_feedback(identity: identity)
          feedback = Legion::Extensions::Agentic::Social::Calibration.feedback(
            content: observation[:content], content_type: observation[:content_type]
          )
          if feedback == :neutral && !observation[:corrected_constraint] && !observation[:reaction]
            return { graded: false, reason: :neutral }
          end
          unless observation.values_at(:advisory_id, :exchange_id, :in_reply_to).any? { |ref| !ref.to_s.empty? }
            return { graded: false, reason: :missing_correlation }
          end

          observation = observation.merge(explicit_feedback: feedback)
          store = apollo_local_store
          claim = Legion::Gaia::ResponseAttribution.claim_feedback(
            identity: identity, observation: observation, store: store
          ) do |receipt, sequence|
            feedback_plan(receipt: receipt, sequence: sequence, observation: observation)
          end
          return claim unless claim[:claimed]

          apply_claimed_feedback(receipt: claim.fetch(:receipt), store: store)
        end
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.evaluate_calibration')
        { graded: false, reason: :calibration_failed }
      end

      # Avoid assigning generic response sentiment to every applied decision.
      # Explicit human preferences can change on their own, without a receipt.
      def calibration_targets(receipt, observation)
        sources = applied_sources_for_receipt(receipt: receipt)
        if observation[:corrected_constraint] && observation[:domain]
          sources = sources.select { |source| source[:domain].to_s == observation[:domain].to_s }
        end
        return sources if sources.one? && sources.first[:source].to_s != 'mind'

        domains = Array(observation[:target_domains])
        sources.select do |source|
          source[:field].to_s == 'working_preference' && domains.include?(source[:domain])
        end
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
        evaluate_calibration(observation) unless observation[:clarification_answered]
        update_preference_profile(identity_str, observation)
        trace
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

        results = result[:results]
        tick_number = result[:tick_number]
        parts = cognitive_marker_base_parts(signals, observations)

        append_memory_markers(parts, results[:memory_retrieval], tick_number, signals)
        append_knowledge_markers(parts, results[:knowledge_retrieval], tick_number)
        append_working_memory_markers(parts, results[:working_memory_integration])
        append_reflection_markers(parts, results[:post_tick_reflection])
        append_action_markers(parts, results[:action_selection], tick_number)

        return if parts.empty?

        log.info("[gaia] cognition tick=#{tick_number} #{parts.join(' ')}")
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :warn, operation: 'gaia.log_cognitive_markers')
      end

      def cognitive_marker_base_parts(signals, observations)
        parts = []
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

        compact = value.strip.gsub(/\s+/, ' ')
        return compact if compact.length <= limit

        "#{compact[0, limit]}..."
      end
    end
  end
end

Legion::Settings.on_reload do |changes|
  next unless changes.keys.any? { |key| key == 'gaia' || key.start_with?('gaia.') }

  Legion::Gaia::Settings.normalize!(values: Legion::Settings[:gaia])
  Legion::Settings[:gaia][:connected] = Legion::Gaia.started?
end
