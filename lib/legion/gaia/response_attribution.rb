# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/settings'
require 'legion/gaia/bond_registry'
require 'legion/gaia/tracker_persistence'
require 'legion/gaia/response_attribution/journal'
require 'legion/gaia/response_attribution/receipts'
require 'legion/gaia/response_attribution/exposures'
require 'legion/gaia/response_attribution/effects'

module Legion
  module Gaia
    # Proposals are not receipts. Learning is permitted only after a durable claim;
    # an interrupted claim is uncertain and must never replay its external effects.
    module ResponseAttribution
      extend Legion::Logging::Helper
      extend Legion::Gaia::ResponseAttribution::Journal
      extend Legion::Gaia::ResponseAttribution::Receipts
      extend Legion::Gaia::ResponseAttribution::Exposures
      extend Legion::Gaia::ResponseAttribution::Effects

      TAGS = %w[gaia response-attribution].freeze
      ID_FIELDS = %i[behavioral_synapse_ids trace_ids adjustment_ids].freeze
      DELIVERED_OUTCOMES = %w[returned sent acknowledged].freeze

      @mutex = Mutex.new
      @states = {}
      @revision = 0
      @clean_revision = 0
      @hydration_failed = false
      # Bounded read index over the durable receipt journal, rebuilt on hydration.
      @correction_receipts = {}
      @pending_exposures = {}

      module_function

      def register_advisory(advisory_id:, identity:, conversation_id:, selected:, exchange_id: nil,
                            dialogue_scope: nil, selection: nil, **)
        return { registered: false, reason: :missing_identity } if identity.to_s.empty?
        return { registered: false, reason: :hydration_failed } if @mutex.synchronize { @hydration_failed }
        return { registered: false, reason: :invalid_advisory } if advisory_id.to_s.empty? || !selected.is_a?(Hash)
        if Legion::Gaia::BondRegistry.blocked?(identity: identity)
          return { registered: false,
                   reason: :identity_blocked }
        end

        policy = Legion::Settings[:gaia][:learning][:attribution]
        Legion::Gaia::Settings.validate_attribution!(policy: policy)
        limit = policy[:max_proposals]
        @mutex.synchronize do
          state = state_for(identity: identity)
          return { registered: false, reason: :identity_erased } if state[:erased]
          if state[:proposals].key?(advisory_id.to_s) ||
             recorded_advisory?(identity: identity, state: state, advisory_id: advisory_id.to_s)
            return { registered: false, reason: :duplicate_advisory }
          end

          proposal = {
            advisory_id: advisory_id.to_s, identity: identity.to_s,
            conversation_id: identifier(value: conversation_id), exchange_id: identifier(value: exchange_id),
            context_key: selected.fetch(:context_key, 'global'), dialogue_scope: dialogue_scope,
            selected: selected, selection: selection&.merge(agent_id: Legion::Gaia.agent_id)
          }
          if delivered_turn?(identity: identity, state: state, proposal: proposal)
            return { registered: false, reason: :duplicate_receipt }
          end

          proposals = state[:proposals]
          (proposals.size - limit + 1).times { proposals.shift }
          proposals[advisory_id.to_s] = copy(value: proposal)
          # An in-flight proposal has no durable delivery and is never resumed.
          { registered: true, advisory_id: advisory_id.to_s }
        end
      end

      def record_applied(advisory_id:, identity:, applied:, store: nil, dialogue_scope: nil, **)
        return { recorded: false, reason: :invalid_receipt } unless applied.is_a?(Hash) && !identity.to_s.empty?
        return { recorded: false, reason: :hydration_failed } if @mutex.synchronize { @hydration_failed }

        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          if Legion::Gaia::BondRegistry.blocked?(identity: identity)
            return { recorded: false,
                     reason: :identity_blocked }
          end

          policy = Legion::Settings[:gaia][:learning][:attribution]
          Legion::Gaia::Settings.validate_attribution!(policy: policy)
          result = @mutex.synchronize do
            prepare_receipt(advisory_id: advisory_id, identity: identity,
                            applied: applied.merge(dialogue_scope: dialogue_scope), policy: policy)
          end
          return result unless result[:recorded]

          durable = persist(store: store, identity: identity.to_s)
          result.merge(recorded: durable, durable: durable, reason: durable ? nil : :persistence_unavailable).compact
        end
      end

      def claim_feedback(identity:, observation:, store: nil, **, &)
        return { claimed: false, reason: :invalid_feedback } unless observation.is_a?(Hash) && !identity.to_s.empty?
        return { claimed: false, reason: :hydration_failed } if @mutex.synchronize { @hydration_failed }

        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          if Legion::Gaia::BondRegistry.blocked?(identity: identity)
            return { claimed: false,
                     reason: :identity_blocked }
          end

          policy = Legion::Settings[:gaia][:learning][:attribution]
          Legion::Gaia::Settings.validate_attribution!(policy: policy)
          limit = policy[:max_corrections]
          result = @mutex.synchronize { prepare_claim(identity: identity, observation: observation, &) }
          return result unless result[:claimed]

          unless persist(store: store, identity: identity.to_s)
            return { claimed: false, reason: :persistence_unavailable, uncertain: true }
          end

          @mutex.synchronize do
            receipt = @states[identity.to_s][:receipts][result[:receipt][:advisory_id]]
            if receipt[:feedback_evidence][:source] == 'explicit'
              index = (@correction_receipts[identity.to_s] ||= [])
              index << receipt
              index.shift(index.size - limit) if index.size > limit
            end
          end

          result
        end
      end

      def complete_feedback(identity:, advisory_id:, feedback_id:, store: nil, growth: nil, **)
        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          result = @mutex.synchronize do
            state = @states[identity.to_s]
            receipt = state&.dig(:receipts, advisory_id.to_s)
            unless receipt && receipt[:status] == 'claimed' && receipt[:feedback_id] == feedback_id.to_s
              next { completed: false, reason: :unmatched_claim }
            end

            next { completed: false, reason: :effects_pending } if receipt.dig(:effects, :remaining)&.any?

            # Keep correlation and explicit correction evidence; drop the proposal.
            receipt[:status] = 'completed'
            receipt.delete(:effects)
            retain_growth(state: state, receipt: receipt, growth: growth) if growth
            receipt.delete(:selected)
            receipt.delete(:visible_adjustment_ids)
            ID_FIELDS.each { |field| receipt.delete(field) }
            changed!(state: state)
            { completed: true, advisory_id: advisory_id.to_s }
          end
          return result unless result[:completed]

          durable = persist(store: store, identity: identity.to_s)
          result.merge(completed: durable, durable: durable, reason: durable ? nil : :persistence_unavailable).compact
        end
      end

      def erase_partner!(identity:, store: nil, **)
        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          @mutex.synchronize do
            state = state_for(identity: identity)
            state[:erased] = true
            state[:proposals].clear
            state[:receipts].clear
            state[:tombstones].clear
            @correction_receipts.delete(identity.to_s)
            @pending_exposures.delete(identity.to_s)
            changed!(state: state)
          end
          durable = persist(store: store, identity: identity.to_s)
          { erased: durable, durable: durable, identity: identity.to_s }
        end
      end

      # A wire response can identify a conversation only while the exact
      # delivery is unambiguous and the owner's dialogue is still current.
      def response_conversation(identity:, response_id:, context_key:, dialogue_scope:, **)
        with_pending_delivery(identity: identity, response_id: response_id, context_key: context_key,
                              dialogue_scope: dialogue_scope) do |receipt|
          receipt[:conversation_id]&.dup
        end
      end

      # A model's assessment of a reaction cannot prove the person ever saw
      # a draft. Only an unambiguous delivered adjustment in this conversation
      # and project can be evaluated through natural-language feedback.
      def delivered_goals(identity:, conversation_id:, context_key:, dialogue_scope: nil, **links)
        return [] unless identifier(value: conversation_id)

        ids = with_pending_delivery(identity: identity, context_key: context_key, conversation_id: conversation_id,
                                    dialogue_scope: dialogue_scope, **links) do |receipt|
          artifact_ids(receipt: receipt, context_key: context_key)
        end
        Array(ids)
      end

      def artifact_ids(receipt:, context_key:, **)
        Array(receipt.dig(:selected, :adjustments)).filter_map do |entry|
          next unless entry[:kind] == 'artifact' && entry[:scope] == context_key

          entry[:goal_id] if Array(receipt[:adjustment_ids]).include?(entry[:adjustment_id])
        end.uniq
      end
      private_class_method :artifact_ids

      def corrections_for(identity:, conversation_id: nil, context_key: nil, **)
        return [] if Legion::Gaia::BondRegistry.blocked?(identity: identity)

        policy = Legion::Settings[:gaia][:learning][:attribution]
        Legion::Gaia::Settings.validate_attribution!(policy: policy)
        limit = policy[:max_corrections]
        @mutex.synchronize do
          next [] if @hydration_failed

          index = Array(@correction_receipts[identity.to_s])
          index = index.last(limit) if index.size > limit
          index.reverse_each.filter_map do |receipt|
            next if receipt.fetch(:context_key, 'global') != (context_key || 'global')

            evidence = receipt[:feedback_evidence]
            next if evidence[:conversation_id] && evidence[:conversation_id].to_s != conversation_id.to_s

            { trace_id: "feedback:#{receipt[:feedback_id]}", trace_type: :episodic,
              domain_tags: ['correction', "partner:#{identity}"], strength: 1.0,
              content_payload: copy(value: Legion::Gaia::Correction.screened(payload: evidence, stored: true)) }
          end
        end
      end

      def copy(value:, **)
        case value
        when Hash then value.to_h { |key, child| [key, copy(value: child)] }
        when Array then value.map { |child| copy(value: child) }
        when String then value.dup
        else value
        end
      end
      private_class_method :copy
    end
  end
end
