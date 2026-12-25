# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/settings'
require 'legion/gaia/bond_registry'
require 'legion/gaia/tracker_persistence'
require 'legion/gaia/response_attribution/journal'
require 'legion/gaia/response_attribution/receipts'
require 'legion/gaia/response_attribution/profiles'
require 'legion/gaia/response_attribution/artifacts'
require 'legion/gaia/response_attribution/claims'
require 'legion/gaia/response_attribution/exposures'
require 'legion/gaia/response_attribution/effects'
require 'legion/gaia/response_attribution/teams'

module Legion
  module Gaia
    # Proposals are not receipts. Learning is permitted only after a durable claim;
    # an interrupted claim is uncertain and must never replay its external effects.
    module ResponseAttribution
      extend Legion::Logging::Helper
      extend Legion::Gaia::ResponseAttribution::Journal
      extend Legion::Gaia::ResponseAttribution::Receipts
      extend Legion::Gaia::ResponseAttribution::Profiles
      extend Legion::Gaia::ResponseAttribution::Artifacts
      extend Legion::Gaia::ResponseAttribution::Claims
      extend Legion::Gaia::ResponseAttribution::Exposures
      extend Legion::Gaia::ResponseAttribution::Effects
      extend Legion::Gaia::ResponseAttribution::Teams

      TAGS = %w[gaia response-attribution].freeze
      ID_FIELDS = %i[behavioral_synapse_ids trace_ids adjustment_ids].freeze
      DELIVERED_OUTCOMES = %w[returned sent acknowledged].freeze

      # Readers share the published rows. Writers replace only the affected
      # owner's changed fields. No storage or caller work belongs in an update.
      Snapshot = ::Data.define(:owners, :revision, :dirty, :generation, :loading) do
        include Legion::Logging::Helper

        def self.empty(revision: 0, **)
          new(owners: {}.freeze, revision: revision, dirty: {}.freeze, generation: Object.new.freeze, loading: false)
        end

        def publish(identity:, state:, changed: false, sequence: 0, **)
          state = state.merge(revision: [state[:revision] + 1, sequence].max) if changed
          state.each_value(&:freeze)
          with(owners: owners.merge(identity => state.freeze).freeze,
               revision: changed ? revision + 1 : revision,
               dirty: changed ? dirty.merge(identity => true).freeze : dirty)
        end

        def durable_owner(identity:, **)
          return if loading || dirty.key?(identity)

          state = owners[identity]
          state unless state&.dig(:erased)
        end
      end
      private_constant :Snapshot

      @journal = Concurrent::AtomicReference.new(Snapshot.empty)

      module_function

      # An interrupted dispatch can retry the exact same check. A later
      # proposal for this turn cannot add guidance to the original request.
      def original_offer?(identity:, conversation_id:, exchange_id:, context_key:, dialogue_scope:, revision:, **)
        state = @journal.get.durable_owner(identity:)
        scope = { identity:, conversation_id:, exchange_id:, context_key:, dialogue_scope: }
        return false unless state && scope.values.all? { |value| Legion::Gaia::Mind::Store.valid_id?(value:) }

        first = state[:proposals].each_value.find { |row| row.slice(*scope.keys) == scope }
        return false unless first && first.dig(:selection, :agent_id) == Legion::Gaia.agent_id

        first.dig(:selection, :revision) == revision
      end

      def register_advisory(advisory_id:, identity:, conversation_id:, selected:, exchange_id: nil,
                            dialogue_scope: nil, selection: nil, **)
        owner = identity.to_s
        id = advisory_id.to_s
        return { registered: false, reason: :missing_identity } if owner.empty?
        return { registered: false, reason: :invalid_advisory } if id.empty? || !selected.is_a?(Hash)

        generation = @journal.get.generation
        policy = Legion::Settings[:gaia][:learning][:attribution]
        Legion::Gaia::Settings.validate_attribution!(policy: policy)
        limit = policy[:max_proposals]
        proposal = proposal_snapshot(advisory_id: id, identity: owner, conversation_id: conversation_id,
                                     exchange_id: exchange_id, dialogue_scope: dialogue_scope,
                                     selected: selected, selection: selection)
        @journal.update do |current|
          if current.loading || !current.generation.equal?(generation)
            return { registered: false, reason: :hydration_failed }
          end
          if Legion::Gaia::BondRegistry.blocked?(identity: owner)
            return { registered: false, reason: :identity_blocked }
          end

          state = current.owners[owner] || empty_owner
          reason = proposal_rejection(identity: owner, state: state, proposal: proposal)
          return { registered: false, reason: reason } if reason

          proposals = state[:proposals].dup
          (proposals.size - limit + 1).times { proposals.shift }
          proposals[id] = proposal
          current.publish(identity: owner, state: state.merge(proposals: proposals))
        end
        { registered: true, advisory_id: id }
      end

      def proposal_snapshot(advisory_id:, identity:, conversation_id:, exchange_id:, dialogue_scope:, selected:,
                            selection:)
        proposal = {
          advisory_id: advisory_id, identity: identity, conversation_id: identifier(value: conversation_id),
          exchange_id: identifier(value: exchange_id), context_key: selected.fetch(:context_key, 'global'),
          dialogue_scope: dialogue_scope, selected: selected,
          selection: selection&.merge(agent_id: Legion::Gaia.agent_id)
        }
        copy(value: proposal).freeze
      end
      private_class_method :proposal_snapshot

      def proposal_rejection(identity:, state:, proposal:)
        return :identity_erased if state[:erased]

        id = proposal[:advisory_id]
        if state[:proposals].key?(id) || recorded_advisory?(identity: identity, state: state, advisory_id: id)
          return :duplicate_advisory
        end

        :duplicate_receipt if delivered_turn?(identity: identity, state: state, proposal: proposal)
      end
      private_class_method :proposal_rejection

      def record_applied(advisory_id:, identity:, applied:, store: nil, dialogue_scope: nil, **, &)
        return { recorded: false, reason: :invalid_receipt } unless applied.is_a?(Hash) && !identity.to_s.empty?

        owner = identity.to_s
        id = advisory_id.to_s
        snapshot = @journal.get
        return { recorded: false, reason: :hydration_failed } if snapshot.loading
        return { recorded: false, reason: :identity_blocked } if Legion::Gaia::BondRegistry.blocked?(identity: owner)

        policy = Legion::Settings[:gaia][:learning][:attribution]
        Legion::Gaia::Settings.validate_attribution!(policy: policy)
        log.debug('Checking delivered advisory', advisory_id: id)
        request = { advisory_id: id, identity: owner, applied: applied.merge(dialogue_scope:), policy: }
        original = snapshot.owners[owner]
        delivery = stage_delivery(request:, state: original, &)
        return delivery unless delivery[:recorded]

        change = @journal.update do |current|
          if current.loading || !current.generation.equal?(snapshot.generation)
            return { recorded: false, reason: :hydration_failed }
          end
          return { recorded: false, reason: :identity_blocked } if Legion::Gaia::BondRegistry.blocked?(identity: owner)

          next_state = delivery[:state]
          state = current.owners[owner]
          unless state.equal?(original)
            revised = recheck_delivery(request:, original:, current: state, next_state:)
            return revised unless revised[:recorded]

            next_state = revised[:state]
          end

          current.publish(identity: owner, state: next_state, changed: true)
        end
        persist_delivery(store:, owner:, change:, id:)
      end

      def persist_delivery(store:, owner:, change:, id:)
        durable = with_log_context(:record_applied) { persist(store:, identity: owner, change:) }
        receipt = copy(value: change.owners.dig(owner, :receipts, id).except(:assistant_spans, :assistant_span_format))
        log.info("[gaia] action=record_applied durable=#{durable} advisory_id=#{id} " \
                 "conversation_id=#{receipt[:conversation_id]} exchange_id=#{receipt[:exchange_id]} " \
                 "response_id=#{receipt[:response_id]}", **receipt.slice(:conversation_id, :exchange_id, :response_id))
        { recorded: durable, durable: durable, advisory_id: id, receipt: receipt,
          reason: durable ? nil : :persistence_unavailable }.compact
      end
      private_class_method :persist_delivery

      def complete_feedback(identity:, advisory_id:, feedback_id:, store: nil, growth: nil, **)
        owner = identity.to_s
        generation = @journal.get.generation
        limit = Legion::Settings[:gaia][:advisory][:max_growth_frames] if growth
        change = @journal.update do |current|
          if current.loading || !current.generation.equal?(generation)
            return { completed: false, reason: :hydration_failed }
          end

          state = current.owners[owner]
          receipt = state&.dig(:receipts, advisory_id.to_s)
          unless receipt && receipt[:status] == 'claimed' && receipt[:feedback_id] == feedback_id.to_s
            return { completed: false, reason: :unmatched_claim }
          end

          return { completed: false, reason: :effects_pending } if receipt.dig(:effects, :remaining)&.any?

          receipt = receipt.merge(status: 'completed')
          state = state.merge(receipts: state[:receipts].dup)
          retain_growth(state: state, receipt: receipt, growth: growth, limit: limit) if growth
          state[:receipts][advisory_id.to_s] = receipt.except(:effects, :selected, :visible_adjustment_ids, *ID_FIELDS)
          current.publish(identity: owner, state: state, changed: true)
        end
        durable = with_log_context(:complete_feedback) { persist(store: store, identity: owner, change: change) }
        { completed: durable, durable: durable, advisory_id: advisory_id.to_s,
          reason: durable ? nil : :persistence_unavailable }.compact
      end

      def erase_partner!(identity:, store: nil, **)
        owner = identity.to_s
        generation = @journal.get.generation
        change = @journal.update do |current|
          return { erased: false, durable: false, identity: owner } unless current.generation.equal?(generation)

          state = empty_owner.merge(erased: true, revision: current.owners.dig(owner, :revision).to_i)
          current.publish(identity: owner, state: state, changed: true)
        end
        durable = with_log_context(:erase_partner!) { persist(store: store, identity: owner, change: change) }
        { erased: durable, durable: durable, identity: owner }
      end

      # A wire response can identify a conversation only while the exact
      # delivery is unambiguous and the owner's dialogue is still current.
      def response_conversation(identity:, response_id:, context_key:, dialogue_scope:, **)
        with_pending_delivery(identity: identity, response_id: response_id, context_key: context_key,
                              dialogue_scope: dialogue_scope) do |receipt|
          receipt[:conversation_id]&.dup
        end
      end

      def corrections_for(identity:, conversation_id: nil, context_key: nil, **)
        return [] if Legion::Gaia::BondRegistry.blocked?(identity: identity)

        policy = Legion::Settings[:gaia][:learning][:attribution]
        Legion::Gaia::Settings.validate_attribution!(policy: policy)
        limit = policy[:max_corrections]
        state = @journal.get.durable_owner(identity: identity.to_s)
        return [] unless state

        index = state[:corrections]
        index = index.last(limit) if index.size > limit
        index.reverse_each.filter_map do |id|
          receipt = state[:receipts].fetch(id)
          next if receipt.fetch(:context_key, 'global') != (context_key || 'global')

          evidence = receipt[:feedback_evidence]
          next if evidence[:conversation_id] && evidence[:conversation_id].to_s != conversation_id.to_s

          { trace_id: "feedback:#{receipt[:feedback_id]}", trace_type: :episodic,
            domain_tags: ['correction', "partner:#{identity}"], strength: 1.0,
            content_payload: copy(value: Legion::Gaia::Correction.screened(payload: evidence, stored: true)) }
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
