# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/apollo/local'
require 'legion/extensions/agentic/memory/trace'
require 'legion/extensions/mesh/helpers/preference_profile'
require 'legion/gaia/audit_observer'
require 'legion/gaia/bond_registry'
require 'legion/gaia/behavioral_synapse'
require 'legion/gaia/tracker_persistence'

module Legion
  module Gaia
    module DeathProtocol
      extend Legion::Logging::Helper

      module_function

      # A durable barrier precedes every destructive action. An interrupted attempt
      # remains blocked and retryable; success never means merely clearing RAM.
      def terminate_bond!(identity:, confirm:, store: nil, **)
        raise ArgumentError, 'confirm: must be true to terminate' unless confirm == true
        raise ArgumentError, 'identity is required' if identity.to_s.strip.empty?

        started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)
        identity = identity.to_s.dup.freeze
        store ||= Legion::Apollo::Local if Legion::Apollo::Local.started?
        log.debug('[gaia] action=terminate_bond status=requested')
        # Startup resumes durable attempts before GAIA admits live operations.
        if Legion::Gaia.started? || Legion::Gaia.shutting_down?
          unavailable = { terminated: false, durable: false, identity: identity, reason: :unavailable, receipt: {} }
          result = Legion::Gaia.with_active_operation(fallback: unavailable) do
            terminate_registered(identity: identity, store: store)
          end
        else
          result = terminate_registered(identity: identity, store: store)
        end

        elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - started
        message = "[gaia] action=terminate_bond terminated=#{result[:terminated]} " \
                  "durable=#{result[:durable]} duration_ms=#{elapsed}"
        if result[:terminated]
          log.info(message)
        elsif result[:reason] == :in_progress
          log.debug { "#{message} reason=in_progress" }
        else
          log.warn("#{message} reason=#{result[:reason] || :erasure_incomplete}")
        end
        result
      end

      def terminate_registered(identity:, store:)
        registry = Legion::Gaia::BondRegistry
        operation = registry.claim_lifecycle!(identity: identity, state: :terminating)
        failed = { terminated: false, durable: false, identity: identity, receipt: {} }
        return failed.merge(reason: :in_progress) unless operation

        unless registry.persist_lifecycle(identity: identity, state: :terminating, store: store, operation: operation)
          return failed.merge(reason: :barrier_not_persisted)
        end

        receipt = build_erasure_receipt(identity: identity, store: store)
        complete = receipt.values.all? { |value| value[:erased] == true || value[:not_applicable] == true }
        complete &&= registry.persist_lifecycle(
          identity: identity, state: :terminated, store: store, operation: operation
        )
        # Standalone GAIA has no LegionIO host event bus.
        if complete && defined?(Legion::Events)
          Legion::Events.emit('gaia.bond.terminated', identity: identity, receipt: receipt)
        end
        { terminated: complete, durable: complete, identity: identity, receipt: receipt }
      ensure
        registry.release_lifecycle!(identity: identity, operation: operation) if operation
      end
      private_class_method :terminate_registered

      # Retain the previously published entry point for existing hosts.
      class << self
        alias terminate_bond terminate_bond!
      end

      def resume_pending(store:, **)
        pending = Legion::Gaia::BondRegistry.lifecycle_identities.reject do |identity|
          Legion::Gaia::BondRegistry.bond_state(identity: identity) == :revoked
        end
        log.debug { "[gaia] action=resume_pending terminations=#{pending.size}" }
        pending.to_h do |identity|
          # Retry even completed barriers: legacy snapshots or interrupted external
          # erasure must not be mistaken for authorization to restore a relationship.
          [identity, terminate_bond!(identity: identity, confirm: true, store: store)]
        end
      end

      def build_erasure_receipt(identity:, store:, **)
        receipt = {
          source_approvals: erase_store(name: :source_approvals, durable: true) do
            Legion::Gaia.erase_source_approvals!(identity: identity)
          end,
          mind: erase_store(name: :mind) { Legion::Gaia.erase_private_mind!(identity: identity) },
          bond: erase_store(name: :bond) { Legion::Gaia::BondRegistry.erase_partner!(identity: identity) },
          behavioral_synapses: erase_store(name: :behavioral_synapses) do
            { erased: true, count: Legion::Gaia::BehavioralSynapse.erase_partner!(identity: identity), durable: false }
          end,
          session: erase_store(name: :session) do
            session_store = Legion::Gaia.session_store
            session_store ? session_store.erase_partner!(identity: identity) : { not_applicable: true }
          end,
          audit: erase_store(name: :audit) do
            observer = Legion::Gaia::AuditObserver.instance
            observer.erase_partner!(identity: identity)
            remaining = observer.learned_data_for(identity: identity)
            { erased: remaining[:routing_preference].nil? && Array(remaining[:tool_predictions]).empty?,
              durable: false }
          end,
          attribution: erase_store(name: :attribution) { Legion::Gaia.erase_attribution!(identity: identity) }
        }
        erase_scoped_traces(identity: identity, receipt: receipt)
        erase_runners(identity: identity, receipt: receipt)
        receipt[:local_snapshots] = Legion::Gaia::TrackerPersistence.erase_identity_entries(
          identity: identity, store: store
        )
        receipt.each do |name, result|
          next if result[:erased] == true || result[:not_applicable] == true

          log.warn("[gaia] action=erase_store store=#{name} " \
                   "reason=#{result[:reason] || :erasure_not_acknowledged}")
        end
        receipt
      end
      private_class_method :build_erasure_receipt

      # Both clients can default to a configured agent. A missing runtime
      # identity must never redirect an erasure to that partition.
      def erase_scoped_traces(identity:, receipt:, **)
        agent_id = Legion::Gaia.agent_id
        unless Legion::Gaia::Mind::Store.valid_id?(value: agent_id)
          receipt[:preferences] = { erased: false, durable: false, reason: :identity_scope_unsupported }
          receipt[:Memory_Traces] = { erased: false, durable: false, reason: :identity_scope_unsupported }
          return
        end

        receipt[:preferences] = erase_store(name: :preferences) do
          Legion::Extensions::Mesh::Helpers::PreferenceProfile.erase_partner!(identity: identity, agent_id: agent_id)
        end
        # A durable store can outlive the runner that wrote it.
        receipt[:Memory_Traces] = erase_store(name: :Memory_Traces, durable: true) do
          client = Legion::Extensions::Agentic::Memory::Trace::Client.new
          result = client.erase_partner!(identity: identity, agent_id: agent_id)
          next result if result.is_a?(Hash) && result[:erased] == false

          result if result.is_a?(Hash) && result[:success] == true && result[:identity] == identity
        end
      end
      private_class_method :erase_scoped_traces

      def erase_runners(identity:, receipt:, **)
        runners = Legion::Gaia.registry&.runner_instances_for(identity: identity) || {}
        runners.each do |name, runner|
          # Memory is mandatory above. Registry owns predictions and their pending index.
          next if %i[Memory_Traces Prediction_Prediction].include?(name)
          # Erasure is an optional hook for dynamically discovered phase runners.
          next unless runner.respond_to?(:erase_partner!)

          receipt[name] = erase_store(name: name) { runner.erase_partner!(identity: identity) }
        end
        receipt[:runners] = erase_store(name: :runners) do
          registry = Legion::Gaia.registry
          registry ? registry.erase_identity!(identity: identity) : { not_applicable: true }
        end
        receipt[:Prediction_Prediction] = receipt[:runners][:prediction] if receipt[:runners][:prediction]
      end
      private_class_method :erase_runners

      def erase_store(name:, durable: false, **)
        result = yield
        if durable && result.is_a?(Hash)
          return result if result[:erased] == true && result[:durable] == true

          return { erased: false, durable: false, reason: result[:reason] || :erasure_not_acknowledged }
        end
        return result if result.is_a?(Hash) && (result.key?(:erased) || result[:not_applicable] == true)

        { erased: false, durable: false, reason: :erasure_not_acknowledged }
      rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
        handle_exception(e, level: :error, operation: 'gaia.death_protocol.erase_store', store: name)
        { erased: false, durable: false, reason: :erasure_failed }
      end
      private_class_method :erase_store
    end
  end
end
