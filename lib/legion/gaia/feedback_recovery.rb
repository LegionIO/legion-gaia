# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/response_attribution'
require 'legion/gaia/tracker_persistence'
require 'legion/gaia/visible_growth'

module Legion
  module Gaia
    # Only a previously admitted human action can produce this plan. Each
    # destination records its own replay key before the journal advances.
    module FeedbackRecovery
      include Legion::Logging::Helper

      private

      def feedback_plan(receipt:, sequence:, observation:)
        feedback = observation[:explicit_feedback]
        targets = feedback == :neutral ? [] : calibration_targets(receipt, observation)
        types = targets.map { |item| (item[:advisory_type] || :partner_hint).to_s }.uniq.sort
        behavior = targets.find { |item| item[:type].to_s == 'synapse' }
        reaction = observation[:reaction]&.slice(:kind, :focus, :domain, :temporary)
        reaction = nil if reaction&.dig(:temporary)
        stages = []
        stages << 'priority' if reaction
        stages << 'correction' if feedback == :negative || receipt.dig(:feedback_evidence, :corrected_constraint)
        stages << 'calibration' if types.any?
        stages << 'behavior' if behavior
        plan = {
          sequence: sequence, generation: observation[:generation], exchange: observation[:observed_exchange_id],
          feedback: feedback.to_s, channel: observation[:channel].to_s, content_type: observation[:content_type].to_s,
          types: types, synapse_id: behavior&.dig(:source_id), reaction: reaction, remaining: stages
        }.compact
        plan.merge(id: feedback_key(receipt: receipt, plan: plan))
      end

      def feedback_key(receipt:, plan:)
        references = receipt.values_at(:identity, :dialogue_scope, :context_key, :conversation_id,
                                       :advisory_id, :exchange_id, :response_id, :feedback_id)
        target = plan.values_at(:generation, :sequence, :exchange, :feedback, :types, :synapse_id, :reaction)
        Digest::SHA256.hexdigest(Legion::JSON.dump([@agent_id, references, target]))
      end

      def recover_feedback(identity: nil, **)
        return unless started? && mind && @persistence_ready && private_capability?(capability: :learn)

        ledger = Legion::Gaia::ResponseAttribution
        Legion::Gaia::TrackerPersistence.write_lock.synchronize do
          pending = ledger.pending_feedback(identity: identity)
          return if pending.empty?

          store = apollo_local_store
          return unless store
          return if ledger.dirty? && !Legion::Gaia::TrackerPersistence.flush_tracker(tracker: ledger, store: store)

          pending.each do |receipt|
            apply_claimed_feedback(receipt: receipt, store: store)
          rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
            handle_exception(e, level: :warn, operation: 'gaia.recover_feedback')
          end
        end
      end

      def feedback_current?(receipt:, plan:)
        owner = receipt[:identity]
        return false unless mind && private_capability?(capability: :learn)
        return false if identity_lifecycle_blocked?(identity: owner)
        return false unless plan[:id] == feedback_key(receipt: receipt, plan: plan)

        state = @mind_store.read(identity: owner)
        return false unless state && state[:generation] == plan[:generation]
        return false unless (state[:history_epoch] || state[:generation]) == receipt[:dialogue_scope]
        return false unless state[:contexts].any? { |context| context[:key] == receipt[:context_key] }

        @mind_store.observed?(identity: owner, event: ['input', receipt[:conversation_id], plan[:exchange]])
      end

      def apply_claimed_feedback(receipt:, store:)
        ledger = Legion::Gaia::ResponseAttribution
        plan = receipt.fetch(:effects)
        return { graded: false, reason: :stale_feedback } unless feedback_current?(receipt: receipt, plan: plan)

        plan[:remaining].dup.each do |stage|
          result = feedback_effect(stage: stage, receipt: receipt, store: store)
          return { graded: false, reason: :feedback_pending } unless result
          unless ledger.checkpoint_feedback(receipt: receipt, stage: stage, result: result, store: store)
            return { graded: false, reason: :learning_flush_failed }
          end
        end
        ledger.complete_feedback(identity: receipt[:identity], advisory_id: receipt[:advisory_id],
                                 feedback_id: receipt[:feedback_id], store: store,
                                 growth: receipt.dig(:effects, :growth))
      end

      def feedback_effect(stage:, receipt:, store:)
        case stage
        when 'priority'
          result = mind.grade(identity: receipt[:identity], receipt: receipt,
                              reaction: receipt.dig(:effects, :reaction))
          {} if result && (result[:recorded] || %i[duplicate superseded explicit_priority].include?(result[:reason]))
        when 'correction'
          result = record_correction_trace(identity: receipt[:identity], applied: receipt)
          {} if result[:stored] && result[:durable]
        when 'calibration'
          calibrate_receipt(receipt: receipt, store: store)
        when 'behavior'
          grade_behavior(receipt: receipt, store: store)
        end
      end

      def calibrate_receipt(receipt:, store:)
        identity = receipt[:identity]
        runner = calibration_runner_for(identity: identity)
        return unless runner

        plan = receipt[:effects]
        result = runner.apply_claimed_feedback(
          identity: identity, agent_id: @agent_id, receipt_id: plan[:id], sequence: plan[:sequence],
          advisory_types: plan[:types], feedback: plan[:feedback], applied: receipt
        )
        return unless result[:success] && result[:receipt_id] == plan[:id] && result[:reaction_score]
        return unless flush_effect?(name: [:calibration, identity], store: store)

        { score: result[:reaction_score] }
      end

      def grade_behavior(receipt:, store:)
        plan = receipt[:effects]
        outcome = calibration_outcome(plan.fetch(:score))
        return {} unless outcome
        return unless Array(receipt[:behavioral_synapse_ids]).include?(plan[:synapse_id])

        result = Legion::Gaia::BehavioralSynapse.record_outcome(
          id: plan[:synapse_id], identity: receipt[:identity], outcome: outcome,
          receipt_id: plan[:id], sequence: plan[:sequence]
        )
        return unless result && result[:found] != false && flush_effect?(name: :behavioral_synapse, store: store)
        return {} unless Legion::Settings[:gaia][:learning][:show_milestones] == true

        message = Legion::Gaia::VisibleGrowth.transition(
          identity: receipt[:identity], entry: result, old_mode: result[:previous_mode],
          context_key: receipt[:context_key], receipt_id: plan[:id]
        )
        return {} unless message

        revision = Legion::Gaia::VisibleGrowth.behavior_revision(entry: result)
        { growth: { synapse_id: plan[:synapse_id], revision: revision } }
      end

      def flush_effect?(name:, store:)
        tracker = Legion::Gaia::TrackerPersistence.registered_trackers.dig(name, :tracker)
        tracker && Legion::Gaia::TrackerPersistence.flush_tracker(tracker: tracker, store: store)
      end
    end
  end
end
