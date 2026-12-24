# frozen_string_literal: true

require 'time'
require 'legion/extensions/agentic/executive/goal_management/research'
require 'legion/gaia/bond_registry'
require 'legion/gaia/mind/goal_jobs'
require 'legion/gaia/mind/reasoning'
require 'legion/gaia/mind/store'
require 'legion/gaia/mind/turn_learning'
require 'legion/gaia/tracker_persistence'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Model calls run outside storage transactions. Validate the result
      # again before committing a delayed reply.
      module Runtime
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::GoalJobs
        include Legion::Gaia::Mind::TurnLearning

        def private_capability?(capability:, additional: [], **options)
          return false unless @containment_ready && @mind_store&.current?

          required = capability == :read ? [:read] : [:read, capability]
          Legion::Extensions::Extinction::Containment.allowed_all?(
            agent_id: @agent_id, capabilities: required.concat(additional), **options.slice(:revision)
          )
        end

        # Standalone Gut may inspect explicitly supplied local evidence. A
        # hosted suggestion or draft also requires live access to this Mind.
        def advisory_access?(identity:, **)
          return false unless Legion::Gaia::Mind::Store.valid_id?(value: identity.to_s)

          config = Legion::Settings[:gaia]
          return false unless config[:enabled] == true && config[:learning][:enabled] == true
          return false if shutdown_pending? || Legion::Gaia::BondRegistry.blocked?(identity: identity)
          return true unless started?

          !router_mode? && private_capability?(capability: :reason, additional: [:learn])
        end

        # Resolve live state only after Runner admits the task. Count it with
        # active heartbeats so shutdown cannot close the store during inference.
        def with_goal_context(tick:, started_at:, operation_id: nil, prepare_only: false, task_id: nil, research: nil,
                              **)
          return unless begin_heartbeat

          begin
            job = { tick: tick, started_at: started_at, operation_id: operation_id, prepare_only: prepare_only }
            active = mind
            unless active && !router_mode? && @started_at.iso8601(9) == started_at
              return release_goal_job(job, 'rejected')
            end

            wake = admit_goal_job(job, task_id)
            return unless wake

            before = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)
            capabilities = {}
            operation = goal_operation(wake)
            if research && wake[:kind] == 'initiative' &&
               Legion::Extensions::Agentic::Executive::GoalManagement::Research.available_tools.any?
              capabilities[:research] = goal_research(wake: wake, provider: research)
              capabilities[:current_source] = goal_source_check(wake: wake) if @current_source
              operation = operation.merge(research: true).freeze
            end
            result = yield mind: active, operation: operation,
                           ready: -> { current_goal_wake?(wake) }, revision: method(:work_policy_revision),
                           owner: method(:work_owner?), ask: Legion::Gaia::Mind::Reasoning.method(:ask),
                           release_check: ->(claim:) { run_release_check(active: active, claim: claim, wake: wake) },
                           **capabilities
            elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - before
            log.info("[gaia] action=goal_step kind=#{wake[:kind]} tick=#{tick} task_id=#{task_id} " \
                     "outcome=#{result.inspect} duration_ms=#{elapsed}", task_id: task_id, duration_ms: elapsed)
            result
          ensure
            begin
              release_goal_job(job, result ? 'stale' : 'failed') if wake
            ensure
              finish_heartbeat
            end
          end
        end

        private

        # The host resolves its own principal. Only the matching, still-live
        # operation can request an SDK client for the configured tools.
        def goal_research(wake:, provider:, **)
          lambda do |current:, operation_id:, names:, **|
            next unless operation_id == wake[:id] && goal_ready?(wake) && current.call

            next unless names.is_a?(Array) && names.any? && names.all?(String)

            allowed = Legion::Extensions::Agentic::Executive::GoalManagement::Research.available_tools
            next unless (names - allowed).empty?

            authorized_owner = lambda do |identity:, **|
              goal_ready?(wake) && Legion::Gaia::Mind::Store.valid_id?(value: identity) &&
                @mind_store.owner_key(identity: identity) == wake[:owner] && current.call
            end
            client = provider.call(worker_id: @agent_id, operation_id: operation_id, names: names,
                                   authorized_owner: authorized_owner)
            log.debug do
              "[gaia] action=goal_research operation_id=#{operation_id} tools=#{names.size} granted=#{!client.nil?}"
            end
            client
          end
        end

        def run_release_check(active:, claim:, wake:)
          policy = release_policy(active: active, wake: wake)
          return unless policy

          active.advance_release_check(claim: claim) do
            policy == release_policy(active: active, wake: wake)
          end
        end

        # A local replay needs the private work grants even with inference
        # disabled. A stale wake or a policy transition cannot authorize it.
        def release_policy(active:, wake:)
          return unless active.equal?(mind) && goal_ready?(wake)
          return unless Legion::Settings[:gaia][:learning][:pursue_goals] == true

          policy = Legion::Extensions::Extinction::Containment.status(agent_id: @agent_id)
          policy[:revision] if policy[:available] && policy[:level].zero?
        end

        def learning_active?(**)
          config = Legion::Settings[:gaia]
          !@mind.nil? && config[:enabled] == true && config[:learning][:enabled] == true
        end

        def understand?(**options)
          started? && !router_mode? && learning_active? && @persistence_ready &&
            Legion::Settings[:gaia][:learning][:understand_conversations] == true &&
            Legion::Gaia::Mind::Reasoning.enabled? &&
            private_capability?(capability: :learn, additional: [:reason], **options.slice(:revision))
        end

        def idle_dream(identity:, context_key:, **)
          return unless understand? && Legion::Gaia::BondRegistry.lifecycle_ready?
          return unless Legion::Settings[:gaia][:learning][:prepare_on_idle] == true

          policy = Legion::Extensions::Extinction::Containment.status(agent_id: @agent_id)
          return unless policy[:available] && policy[:level].zero?

          view = with_mind(identity, {}) do |active|
            pursue = Legion::Settings[:gaia][:learning][:pursue_goals] == true &&
                     private_capability?(capability: :pursue)
            active.dream_context(identity: identity, context_key: context_key, pursue: pursue)
          end
          view.merge(policy: policy[:revision]) if view && view[:evidence]
        end

        def current_dream?(context:, **)
          return false if shutting_down? || !@sensory_buffer.empty?

          idle_dream(identity: context[:identity],
                     context_key: context[:context_key]) == context[:dream].except(:record, :defer, :selection)
        end

        def understand_frame(frame:, previous_response:, history: nil, **)
          identity = frame.authenticated_identity
          active = mind
          return yield(nil) unless active && reason_about?(frame, identity)

          view = with_active_operation(fallback: nil) do
            frame_reader(active: active, frame: frame, identity: identity,
                         previous_response: previous_response, &history)
          end
          result = interpret_frame(frame: frame, view: view, active: active, identity: identity) if view
          result = result.merge(view.slice(:assistant_echo)) if result && view.key?(:assistant_echo)
          return yield(result) if result&.dig(:status) == :queued

          reason = interpretation_rejection(active: active, view: view, result: result)
          return { ingested: false, learned: false, reason: reason } if reason

          yield(understand? ? result : nil)
        end

        def interpret_frame(frame:, view:, active:, identity:, **)
          case turn_execution(frame: frame, view: view)
          when :ineligible then return { status: :ineligible }
          when :learning_job
            return { status: :stale } if view[:dialogue_anchor] && !current_interpretation_view?(
              active: active, view: view, identity: identity
            )

            return view.merge(status: :queued)
          end

          Legion::Gaia::Mind::Reasoning.interpret(view: view) do
            current_interpretation_view?(active: active, view: view, identity: identity)
          end
        end

        def current_interpretation_view?(active:, view:, identity:, **)
          active.equal?(@mind) && !identity_lifecycle_blocked?(identity: identity) &&
            active.dialogue_current?(identity: identity, view: view) && understand?(revision: view.fetch(:policy))
        end

        def interpretation_rejection(active:, view:, result:)
          config = Legion::Settings[:gaia]
          return :learning_paused unless config[:enabled] == true && config[:learning][:enabled] == true
          return :stale_session unless active.equal?(@mind) && started?
          return :policy_changed unless private_capability?(capability: :read)

          if result&.dig(:status) == :stale
            # A newer turn can invalidate the dialogue without changing any grant.
            return :stale_interpretation if view[:dialogue_anchor] && understand?(revision: view[:policy])

            return :policy_changed
          end
          :policy_changed if view && !current_policy?(view)
        end

        def current_policy?(view, capability: :reason)
          Legion::Extensions::Extinction::Containment.allowed?(
            agent_id: @agent_id, capability: capability, revision: view[:policy]
          )
        end

        def reason_about?(frame, identity)
          frame.human_direct? && frame.text? && Legion::Gaia::Mind::Store.valid_id?(value: identity) &&
            frame.bound_human?(identity: identity) &&
            !excluded_turn?(metadata: frame.metadata) && understand?
        end

        def frame_reader(active:, frame:, identity:, previous_response:, **, &)
          return unless active.equal?(mind) && understand? && !identity_lifecycle_blocked?(identity: identity)

          policy = Legion::Extensions::Extinction::Containment.status(agent_id: @agent_id)
          return unless policy[:available] && policy[:level].zero?

          conversation = frame.metadata[:conversation_id] || input_session(frame, identity)&.id
          exchange = frame.metadata[:exchange_id] || frame.id
          view = active.prepare_turn(frame: frame, identity: identity, conversation: conversation,
                                     exchange: exchange, previous_response: previous_response, &)
          view&.merge(policy: policy[:revision], conversation_id: conversation.to_s.dup.freeze,
                      exchange_id: exchange.to_s.dup.freeze)
        rescue Sequel::Error, IOError, Legion::JSON::ParseError => e
          handle_exception(e, level: :warn, operation: 'gaia.mind.read_turn')
          nil
        end

        def input_session(frame, identity)
          @session_store&.find_or_create(identity: identity || :anonymous,
                                         session_continuity_id: frame.session_continuity_id)
        end

        def idle_work_allowed?
          goal_access? && @sensory_buffer.empty?
        end

        def work_policy_revision
          return unless goal_access? && understand? && Legion::Settings[:gaia][:learning][:prepare_on_idle] == true &&
                        Legion::Settings[:gaia][:learning][:pursue_goals] == true && Legion::Gaia::BondRegistry.lifecycle_ready?

          policy = Legion::Extensions::Extinction::Containment.status(agent_id: @agent_id)
          policy[:revision] if policy[:available] && policy[:level].zero?
        end

        def work_owner?(owner:)
          Legion::Gaia::BondRegistry.authorized_owner? do |identity|
            Legion::Gaia::Mind::Store.valid_id?(value: identity) && @mind_store.owner_key(identity: identity) == owner
          end
        end
      end
    end
  end
end
