# frozen_string_literal: true

require 'time'
require 'legion/gaia/bond_registry'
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

        def private_capability?(capability:, **)
          return true unless @mind_store

          @containment_ready && Legion::Extensions::Extinction::Containment.allowed?(
            agent_id: @agent_id, capability: capability
          )
        end

        # Resolve live state only after Runner admits the task. Count it with
        # active heartbeats so shutdown cannot close the store during inference.
        def with_goal_context(tick:, started_at:, **)
          return unless begin_heartbeat

          begin
            active = mind
            return unless active && !router_mode? && @started_at.iso8601(9) == started_at

            yield mind: active, lock: Legion::Gaia::TrackerPersistence.write_lock,
                  ready: -> { @tick_count == tick && idle_work_allowed? }, revision: method(:work_policy_revision),
                  owner: method(:work_owner?), ask: Legion::Gaia::Mind::Reasoning.method(:ask)
          ensure
            finish_heartbeat
          end
        end

        private

        def understand?
          started? && !router_mode? && mind && @persistence_ready &&
            Legion::Settings[:gaia][:learning][:understand_conversations] == true &&
            Legion::Gaia::Mind::Reasoning.enabled? &&
            private_capability?(capability: :reason)
        end

        def idle_dream(identity:, context_key:, **)
          unless understand? && Legion::Gaia::BondRegistry.lifecycle_ready? && Legion::Settings[:gaia][:learning][:prepare_on_idle]
            return
          end

          policy = Legion::Extensions::Extinction::Containment.status(agent_id: @agent_id)
          return unless policy[:available] && policy[:level].zero?

          view = with_mind(identity, {}) do |active|
            active.dream_context(identity: identity, context_key: context_key)
          end
          view.merge(policy: policy[:revision]) if view && view[:evidence]
        end

        def current_dream?(context:, **)
          return false if shutting_down? || !@sensory_buffer.empty?

          idle_dream(identity: context[:identity],
                     context_key: context[:context_key]) == context[:dream].except(:record)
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
            (frame.resolved_principal_id || %w[slack teams].include?(frame.channel_id.to_s)) &&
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

        # Called under the existing heartbeat lock. The indexed lookup avoids
        # generating an Executive task for every idle heartbeat.
        def goal_job(result:)
          return unless mind && idle_work_allowed?

          prepare_only = Array(result[:phases_scheduled]).include?(:memory_audit) || work_policy_revision.nil?
          return unless @mind_store.work_due?(prepare_only: prepare_only)

          { tick: @tick_count, started_at: @started_at.iso8601(9), prepare_only: prepare_only }
        end

        def idle_work_allowed?
          started? && @persistence_ready && @sensory_buffer.empty? && mind &&
            Legion::Settings[:gaia][:learning][:prepare_on_idle] == true && private_capability?(capability: :learn) &&
            private_capability?(capability: :pursue) && Legion::Gaia::BondRegistry.lifecycle_ready?
        end

        def work_policy_revision
          return unless understand? && Legion::Settings[:gaia][:learning][:prepare_on_idle] == true &&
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
