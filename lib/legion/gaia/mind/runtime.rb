# frozen_string_literal: true

require 'time'
require 'legion/gaia/bond_registry'
require 'legion/gaia/mind/goal_jobs'
require 'legion/gaia/mind/reasoning'
require 'legion/gaia/mind/store'
require 'legion/gaia/tracker_persistence'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Coordinate model I/O outside the tracker monitor, tick mutex and SQL
      # transactions. A delayed reply cannot cross a reboot or an edit.
      module Runtime
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::GoalJobs

        def private_capability?(capability:, **)
          return false unless @containment_ready && @mind_store&.current?

          policy = Legion::Extensions::Extinction::Containment
          return false unless policy.allowed?(agent_id: @agent_id, capability: :read)

          capability == :read || policy.allowed?(agent_id: @agent_id, capability: capability)
        end

        # Standalone Gut may inspect explicitly supplied local evidence. A
        # hosted suggestion or draft also requires live access to this Mind.
        def advisory_access?(identity:, **)
          return false unless Legion::Gaia::Mind::Store.valid_id?(value: identity.to_s)

          config = Legion::Settings[:gaia]
          return false unless config[:enabled] == true && config[:learning][:enabled] == true
          return false if shutdown_pending? || Legion::Gaia::BondRegistry.blocked?(identity: identity)
          return true unless started?

          !router_mode? && %i[read reason learn].all? { |capability| private_capability?(capability: capability) }
        end

        # Resolve live state only after Runner admits the task. Count it with
        # active heartbeats so shutdown cannot close the store during inference.
        def with_goal_context(tick:, started_at:, operation_id: nil, prepare_only: false, task_id: nil, **)
          return unless begin_heartbeat

          begin
            job = { tick: tick, started_at: started_at, operation_id: operation_id, prepare_only: prepare_only }
            active = mind
            unless active && !router_mode? && @started_at.iso8601(9) == started_at
              return release_goal_job(job, 'rejected')
            end

            lock = Legion::Gaia::TrackerPersistence.write_lock
            wake = lock.synchronize { admit_goal_job(job, task_id) }
            return unless wake

            result = yield mind: active, lock: lock, operation: wake.slice(:owner, :generation, :id, :kind, :key),
                           ready: -> { goal_ready?(wake) }, revision: method(:work_policy_revision),
                           owner: method(:work_owner?), ask: Legion::Gaia::Mind::Reasoning.method(:ask),
                           release_check: ->(claim:) { run_release_check(active: active, claim: claim, wake: wake) }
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

        def run_release_check(active:, claim:, wake:)
          lock = Legion::Gaia::TrackerPersistence.write_lock
          policy = lock.synchronize { release_policy(active: active, wake: wake) }
          return unless policy

          active.advance_release_check(claim: claim, lock: lock) do
            policy == release_policy(active: active, wake: wake)
          end
        end

        # A local replay needs the private work grants even with inference
        # disabled. A stale wake or a policy transition cannot authorize it.
        def release_policy(active:, wake:)
          return unless @goal_wake.equal?(wake) && active.equal?(mind) && goal_ready?(wake)
          return unless Legion::Settings[:gaia][:learning][:pursue_goals] == true

          policy = Legion::Extensions::Extinction::Containment.status(agent_id: @agent_id)
          policy[:revision] if policy[:available] && policy[:level].zero?
        end

        def understand?
          started? && !router_mode? && mind && @persistence_ready &&
            Legion::Settings[:gaia][:learning][:understand_conversations] == true &&
            Legion::Gaia::Mind::Reasoning.enabled? &&
            private_capability?(capability: :learn) && private_capability?(capability: :reason)
        end

        def idle_dream(identity:, context_key:, **)
          unless understand? && Legion::Gaia::BondRegistry.lifecycle_ready? && Legion::Settings[:gaia][:learning][:prepare_on_idle]
            return
          end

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

        def understand_frame(frame, previous_response)
          identity = frame.authenticated_identity
          active = mind
          lock = Legion::Gaia::TrackerPersistence.write_lock
          return yield(nil) if !active || lock.mon_owned? || !reason_about?(frame, identity)

          active.serialize_turn(identity: identity) do
            view = lock.synchronize { frame_reader(active, frame, identity, previous_response) }
            result = Legion::Gaia::Mind::Reasoning.interpret(view: view) do
              lock.synchronize do
                active.equal?(mind) && understand? && !identity_lifecycle_blocked?(identity: identity) &&
                  current_policy?(view)
              end
            end
            lock.synchronize do
              reason = interpretation_rejection(active: active, view: view, result: result)
              return { ingested: false, learned: false, reason: reason } if reason

              yield(understand? ? result : nil)
            end
          end
        end

        def interpretation_rejection(active:, view:, result:)
          config = Legion::Settings[:gaia]
          return :learning_paused unless config[:enabled] == true && config[:learning][:enabled] == true
          return :stale_session unless active.equal?(mind) && started?

          :policy_changed if result&.dig(:status) == :stale || (view && !current_policy?(view))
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

        def frame_reader(active, frame, identity, previous_response)
          return unless active.equal?(mind) && understand? && !identity_lifecycle_blocked?(identity: identity)

          policy = Legion::Extensions::Extinction::Containment.status(agent_id: @agent_id)
          return unless policy[:available] && policy[:level].zero?

          conversation = frame.metadata[:conversation_id] || input_session(frame, identity)&.id
          active.prepare_turn(frame: frame, identity: identity, conversation: conversation,
                              exchange: frame.metadata[:exchange_id] || frame.id,
                              previous_response: previous_response)&.merge(policy: policy[:revision])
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
