# frozen_string_literal: true

require 'concurrent/map'
require 'digest/sha2'
require 'legion/extensions/agentic/learning/turn_jobs'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/response_attribution'
require 'legion/gaia/tracker_persistence'
require 'legion/gaia/visible_growth'

module Legion
  module Gaia
    @feedback_jobs = Concurrent::Map.new
    @active_feedback_plans = Concurrent::Map.new

    # A queued task is only a wake-up. The journal owns the verified claim,
    # its sequence, and the exact stages left to apply after a restart.
    module FeedbackJobs
      include Legion::Logging::Helper

      private

      def dispatch_claimed_feedback(receipt:, store:)
        unless Legion::Extensions::Agentic::Learning::TurnJobs.hosted?
          return apply_claimed_feedback(receipt: receipt, store: store)
        end

        queue_feedback(identity: receipt.fetch(:identity))
      end

      def recover_feedback(identity: nil, **)
        return unless started? && mind && @persistence_ready && private_capability?(capability: :learn)

        pending = Legion::Gaia::ResponseAttribution.pending_feedback(identity: identity)
        return if pending.empty?

        log.debug("Pending feedback receipts=#{pending.size}", count: pending.size)
        return resume_feedback(pending: pending) unless Legion::Extensions::Agentic::Learning::TurnJobs.hosted?

        pending.map { |receipt| receipt[:identity] }.uniq.each { |owner| queue_feedback(identity: owner) }
      end

      def queue_feedback(identity:)
        unless Legion::Extensions::Agentic::Learning::TurnJobs.available?
          log.warn('Feedback deferred because the learning worker is unavailable')
          return { success: false, status: :deferred }
        end

        key = [@snapshot_generation, identity.dup.freeze].freeze
        ticket = { id: Object.new.freeze }.freeze
        active = @feedback_jobs.compute(key) do |prior|
          next ticket unless prior

          prior[:running] ? prior.merge(again: true).freeze : prior
        end
        unless active.equal?(ticket)
          log.debug('Feedback joined an existing learning job', running: active[:running] == true)
          return { success: true, status: :queued }
        end

        cleanup = -> { @feedback_jobs.delete_pair(key, ticket) }
        operation = -> { perform_feedback_job(key: key, ticket: ticket) }
        result = Legion::Extensions::Agentic::Learning::TurnJobs.submit(
          principal: scheduled_principal, operation: operation, cleanup: cleanup
        )
        accepted = result.is_a?(Hash) && result[:success] == true && result[:status] == :queued
        if accepted
          log.debug('Feedback queued for the learning worker')
          result
        else
          log.warn('Feedback job was not admitted', status: result.is_a?(Hash) ? result[:status] : :rejected)
          { success: false, status: :deferred }
        end
      ensure
        cleanup&.call unless accepted
      end

      def perform_feedback_job(key:, ticket:)
        stale = { success: false, status: :stale }
        running = @feedback_jobs.replace_pair(key, ticket, ticket.merge(running: true).freeze)
        return stale unless running

        started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
        result = with_active_operation(fallback: stale) do
          boot, identity = key
          next stale unless @snapshot_generation.equal?(boot) && started? && mind && @persistence_ready
          next stale unless private_capability?(capability: :learn) && !identity_lifecycle_blocked?(identity: identity)

          with_log_context(:recover_feedback) { drain_feedback(identity: identity) }
        end
      ensure
        finish_feedback_job(key: key, result: result) if running
        if started
          duration = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
          status = result&.dig(:status) || :failed
          message = "Feedback job finished status=#{status} duration_ms=#{duration}"
          if result&.dig(:success)
            log.info(message, status: status, duration_ms: duration)
          else
            log.warn(message, status: status, duration_ms: duration)
          end
        end
      end

      # Include claims admitted during a grade, even when this worker holds
      # the only engine slot. Never spin on a failed or superseded stage.
      def drain_feedback(identity:)
        remaining = Legion::Settings[:gaia][:learning][:attribution][:max_recent_receipts]
        result = { success: false, status: :stale }
        learned = false
        remaining.times do
          pending = Legion::Gaia::ResponseAttribution.pending_feedback(identity: identity).first(remaining)
          break if pending.empty?

          result = resume_feedback(pending: pending)
          learned ||= result[:status] == :learned
          remaining -= pending.length
          break if remaining.zero? || !result[:success]
        end
        learned && result[:success] ? { success: true, status: :learned } : result
      end

      def finish_feedback_job(key:, result:)
        # Release before checking for another batch. A new arrival either
        # signalled this worker or can now submit its own wake-up.
        job = @feedback_jobs.delete(key)
        return unless job[:again] || result&.dig(:success)

        boot, identity = key
        unless @snapshot_generation.equal?(boot) && started? && Legion::Extensions::Agentic::Learning::TurnJobs.hosted?
          return
        end
        return if Legion::Gaia::ResponseAttribution.pending_feedback(identity: identity).empty?

        queue_feedback(identity: identity)
      end

      def resume_feedback(pending:)
        return { success: false, status: :stale } if pending.empty?

        store = apollo_local_store
        ledger = Legion::Gaia::ResponseAttribution
        return { success: false, status: :deferred } unless store
        if ledger.dirty? && !Legion::Gaia::TrackerPersistence.flush_tracker(tracker: ledger, store: store)
          return { success: false, status: :deferred }
        end

        results = pending.map do |receipt|
          apply_claimed_feedback(receipt: receipt, store: store)
        rescue *Legion::Gaia::TrackerPersistence::STORAGE_ERRORS => e
          handle_exception(e, level: :warn, operation: 'gaia.recover_feedback')
          { graded: false, reason: :learning_flush_failed }
        end
        if results.all? { |row| row[:completed] == true }
          return { success: true, status: results.any? { |row| row[:feedback_recorded] } ? :learned : :interpreted }
        end
        return { success: false, status: :stale } if results.all? { |row| row[:reason] == :stale_feedback }
        return { success: false, status: :failed } if results.any? { |row| row[:reason] == :learning_flush_failed }

        { success: false, status: :deferred }
      end
    end

    # Only a previously admitted human action can produce this plan. Each
    # destination records its own replay key before the journal advances.
    module FeedbackRecovery
      include Legion::Logging::Helper
      include Legion::Gaia::FeedbackJobs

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
        stages << 'correction' if receipt.dig(:feedback_evidence, :source) == 'explicit'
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

      # Only the first observer of a durable plan should invoke its destination.
      def apply_claimed_feedback(receipt:, store:)
        plan = receipt.fetch(:effects)
        id = plan.fetch(:id)
        return { graded: false, reason: :feedback_pending } if @active_feedback_plans.put_if_absent(id, plan)

        begin
          return { graded: false, reason: :stale_feedback } unless feedback_current?(receipt: receipt, plan: plan)

          result = advance_feedback(receipt: receipt, store: store)
          status = result[:completed] ? :completed : result[:reason]
          log.info("[gaia] action=apply_feedback status=#{status} sequence=#{plan[:sequence]} " \
                   "conversation_id=#{receipt[:conversation_id]} exchange_id=#{receipt[:exchange_id]} " \
                   "response_id=#{receipt[:response_id]} observed_exchange_id=#{plan[:exchange]} " \
                   "feedback_id=#{receipt[:feedback_id]}", advisory_id: receipt[:advisory_id], status: status)
          result
        ensure
          @active_feedback_plans.delete(id)
        end
      end

      def advance_feedback(receipt:, store:)
        ledger = Legion::Gaia::ResponseAttribution
        plan = receipt.fetch(:effects)
        # Completion retires the receipt even when every destination declined
        # or already applied its effect. Only count writes made on this pass.
        changed = false
        plan[:remaining].dup.each do |stage|
          return { graded: false, reason: :feedback_pending } unless ledger.feedback_ready?(receipt: receipt)

          log.debug("Applying feedback stage=#{stage} feedback_id=#{receipt[:feedback_id]}",
                    stage: stage, sequence: plan[:sequence])
          result = feedback_effect(stage: stage, receipt: receipt, store: store)
          unless result
            log.warn("Feedback stage pending stage=#{stage} feedback_id=#{receipt[:feedback_id]}",
                     stage: stage, sequence: plan[:sequence])
            return { graded: false, reason: :feedback_pending }
          end
          unless ledger.checkpoint_feedback(receipt: receipt, stage: stage, result: result, store: store)
            return { graded: false, reason: :learning_flush_failed }
          end

          changed ||= result[:changed] == true
        end
        return { graded: false, reason: :feedback_pending } unless ledger.feedback_ready?(receipt: receipt)

        completion = ledger.complete_feedback(identity: receipt[:identity], advisory_id: receipt[:advisory_id],
                                              feedback_id: receipt[:feedback_id], store: store,
                                              growth: receipt.dig(:effects, :growth))
        completion.merge(feedback_recorded: changed && completion[:completed] && completion[:durable])
      end

      def feedback_effect(stage:, receipt:, store:)
        case stage
        when 'priority'
          result = mind.grade(identity: receipt[:identity], receipt: receipt,
                              reaction: receipt.dig(:effects, :reaction))
          return unless result
          return result.slice(:changed) if result[:recorded]

          {} if %i[duplicate superseded explicit_priority].include?(result[:reason])
        when 'correction'
          result = record_correction_trace(identity: receipt[:identity], applied: receipt)
          { changed: result[:replayed] == false } if result[:stored] && result[:durable]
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

        { score: result[:reaction_score], changed: result[:replayed] == false }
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

        effect = { changed: result[:replayed] == false }
        return effect unless Legion::Settings[:gaia][:learning][:show_milestones] == true

        message = Legion::Gaia::VisibleGrowth.transition(
          identity: receipt[:identity], entry: result, old_mode: result[:previous_mode],
          context_key: receipt[:context_key], receipt_id: plan[:id]
        )
        return effect unless message

        revision = Legion::Gaia::VisibleGrowth.behavior_revision(entry: result)
        effect.merge(growth: { synapse_id: plan[:synapse_id], revision: revision })
      end

      def flush_effect?(name:, store:)
        tracker = Legion::Gaia::TrackerPersistence.registered_trackers.dig(name, :tracker)
        tracker && Legion::Gaia::TrackerPersistence.flush_tracker(tracker: tracker, store: store)
      end
    end
  end
end
