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

        store ||= Legion::Apollo::Local if Legion::Apollo::Local.started?
        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          unless Legion::Gaia::BondRegistry.persist_lifecycle(identity: identity, state: :terminating, store: store)
            return { terminated: false, durable: false, identity: identity.to_s, reason: :barrier_not_persisted,
                     receipt: {} }
          end

          receipt = build_erasure_receipt(identity: identity.to_s, store: store)
          complete = receipt.values.all? { |value| value[:erased] == true || value[:not_applicable] == true }
          complete &&= Legion::Gaia::BondRegistry.persist_lifecycle(
            identity: identity, state: :terminated, store: store
          )
          # Standalone GAIA has no LegionIO host event bus.
          if complete && defined?(Legion::Events)
            Legion::Events.emit('gaia.bond.terminated', identity: identity.to_s, receipt: receipt)
          end
          { terminated: complete, durable: complete, identity: identity.to_s, receipt: receipt }
        end
      end

      # Retain the previously published entry point for existing hosts.
      class << self
        alias terminate_bond terminate_bond!
      end

      def resume_pending(store:, **)
        pending = Legion::Gaia::BondRegistry.lifecycle_identities.reject do |identity|
          Legion::Gaia::BondRegistry.bond_state(identity: identity) == :revoked
        end
        pending.to_h do |identity|
          # Retry even completed barriers: legacy snapshots or interrupted external
          # erasure must not be mistaken for authorization to restore a relationship.
          [identity, terminate_bond!(identity: identity, confirm: true, store: store)]
        end
      end

      def build_erasure_receipt(identity:, store:, **)
        receipt = {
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
          attribution: erase_store(name: :attribution) { Legion::Gaia.erase_attribution!(identity: identity) },
          preferences: erase_store(name: :preferences) do
            Legion::Extensions::Mesh::Helpers::PreferenceProfile.erase_partner!(
              identity: identity, agent_id: Legion::Gaia.agent_id
            )
          end
        }
        erase_runners(identity: identity, receipt: receipt)
        receipt[:local_snapshots] = Legion::Gaia::TrackerPersistence.erase_identity_entries(
          identity: identity, store: store
        )
        receipt
      end
      private_class_method :build_erasure_receipt

      def erase_runners(identity:, receipt:, **)
        runners = Legion::Gaia.registry&.runner_instances_for(identity: identity) || {}
        runners.each do |name, runner|
          next if name == :Prediction_Prediction # Registry erases the provider and its pending index together.
          # Erasure is an optional hook for dynamically discovered phase runners.
          next unless runner.respond_to?(:erase_partner!)

          receipt[name] = erase_store(name: name) do
            if name == :Memory_Traces
              runner.erase_partner!(identity: identity, agent_id: Legion::Gaia.agent_id)
            else
              runner.erase_partner!(identity: identity)
            end
          end
        end
        receipt[:runners] = erase_store(name: :runners) do
          registry = Legion::Gaia.registry
          registry ? registry.erase_identity!(identity: identity) : { not_applicable: true }
        end
        receipt[:Prediction_Prediction] = receipt[:runners][:prediction] if receipt[:runners][:prediction]
      end
      private_class_method :erase_runners

      def erase_store(name:, **)
        result = yield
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
