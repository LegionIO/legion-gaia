# frozen_string_literal: true

require 'concurrent/atomic/atomic_boolean'
require 'concurrent/atomic/atomic_reference'
require 'legion/extensions/agentic/executive/goal_management/work_cycle'
require 'legion/extensions/agentic/language/settings'
require 'legion/gaia/response_attribution'
require 'legion/gaia/sensory_buffer'
require 'legion/gaia/mind/store'
require 'legion/gaia/mind/agenda'
require 'legion/gaia/mind/preparation'
require 'legion/gaia/mind/experience'
require 'legion/gaia/mind/guidance'
require 'legion/gaia/mind/observations'
require 'legion/gaia/mind/activity'
require 'legion/gaia/mind/goal_review'
require 'legion/gaia/mind/pending_tick'
require 'legion/gaia/mind/conversation'
require 'legion/gaia/mind/deferred_interpretation'
require 'legion/gaia/mind/contact'
require 'legion/gaia/mind/references'
require 'legion/gaia/mind/attachment'
require 'legion/gaia/mind/bond_evidence'
require 'legion/gaia/mind/release_check'
require 'legion/gaia/settings'
require 'legion/extensions/agentic/social/calibration/feedback'
require 'legion/logging/helper'

module Legion
  module Gaia
    # An instance owns its strategy history. Human evidence and commitments
    # never leave the relationship that earned them.
    class Mind
      include Legion::Logging::Helper
      include Legion::Gaia::Mind::Guidance
      include Legion::Gaia::Mind::Observations
      include Legion::Gaia::Mind::Activity
      include Legion::Gaia::Mind::GoalReview
      include Legion::Gaia::Mind::PendingTick
      include Legion::Gaia::Mind::Conversation
      include Legion::Gaia::Mind::DeferredInterpretation
      include Legion::Gaia::Mind::Contact
      include Legion::Gaia::Mind::References
      include Legion::Gaia::Mind::Attachment
      include Legion::Gaia::Mind::ReleaseCheck

      FEEDBACK = %w[resolved abandoned disconfirmed].freeze

      def initialize(store:, registry: nil, installation: nil, **, &measurement_owner)
        @store = store
        @measurement_owner = measurement_owner
        @measurement_wake = Concurrent::AtomicBoolean.new(false)
        @registry = registry
        @agent_id = store.agent_id
        @installation = installation
        @turns = Concurrent::AtomicReference.new({}.freeze)
        @standing_profile = Legion::Gaia::Mind::StandingProfile.new
        @references = Concurrent::AtomicReference.new({}.freeze)
      end

      def agent_id(**) = @agent_id

      def observe(identity:, conversation_id:, exchange_id:, content:, content_type: :text, project: nil,
                  interpretation: nil, **metadata)
        replay_key = metadata[:event_key]
        reason = contact_rejection(identity: identity, conversation_id: conversation_id, exchange_id: exchange_id,
                                   project: project, replay_key: replay_key)
        if reason
          log.warn("[gaia] action=observe status=rejected reason=#{reason}")
          return { recorded: false, reason: reason }
        end

        key = turn_key(identity, conversation_id, exchange_id)
        event = ['input', conversation_id, exchange_id]
        origin = { identity: identity, conversation: conversation_id, project: project,
                   submitted: metadata[:submitted_exchange_id] }
        prior = legacy_input(**origin)
        return prior if prior

        recover_exposures(identity: identity)
        retry_digest = @store.digest(parts: [project, content]) if replay_key
        unless @store.observed?(identity: identity, event: event, replay_key: replay_key)
          references = turn_references(identity: identity, project: project)
        end
        previous = @turns.get
        metadata.merge!(conversation_id: conversation_id, exchange_id: exchange_id)
        result, turn = commit_contact(origin: origin, event: event, retry_digest: retry_digest, references: references,
                                      content: content, content_type: content_type, interpretation: interpretation,
                                      metadata: metadata)
        @measurement_wake.make_true if result[:recorded] || result[:reason] == :duplicate
        if result[:recorded]
          cache_turn(identity: identity, key: key, turn: turn, result: result, previous: previous, digest: retry_digest)
          log.info do
            "[gaia] action=observe status=recorded event_id=#{result[:event_id]} scope=#{result[:scope]} " \
              "execution=#{result[:interpretation_key] ? :deferred : :immediate} trace=#{result[:trace_status]} " \
              "observations=#{result[:observations]} interpreted=#{result[:interpreted]} task=#{result[:task]}"
          end
        elsif result[:reason] == :duplicate
          log.debug { "[gaia] action=observe status=duplicate exchange_id=#{exchange_id} retry=#{result[:same_turn]}" }
        else
          log.warn("[gaia] action=observe status=rejected exchange_id=#{exchange_id} reason=#{result[:reason]}")
        end
        result
      end

      # Revalidation needs the current relationship, without building its agenda and activity report.
      def imprint_state(identity:, **)
        return if @installation && !Legion::Gaia.mind.equal?(self)

        state = @store.read(identity: identity, empty: true)
        return unless state
        return if state[:observations].zero? && state[:contexts].empty? && mesh_preferences(identity).empty?

        Legion::Gaia::Mind::Experience.imprint_for(state: state)
      end

      def report(identity:, project: nil, conversation_id: nil, runtime: nil, **)
        return { available: false, reason: :invalid_scope } unless valid_project?(project)
        return { available: false, reason: :unavailable } if @installation && !Legion::Gaia.mind.equal?(self)

        state = @store.read(identity: identity, empty: true)
        return { available: false, reason: :identity_blocked } unless state

        seeds = mesh_preferences(identity)
        if state[:observations].zero? && state[:contexts].empty? && seeds.empty?
          log.debug('[gaia] action=mind_report status=unavailable reason=unfamiliar')
          return { available: false, reason: :unfamiliar }
        end

        profile = experience(state, project)
        return { available: false, reason: :project_capacity } unless profile

        summary = profile.report(seeds: seeds).merge(profile.partnership.report)
        count = reference_count(scope: profile.partnership.reference_scope, owner: state[:owner])
        summary[:bootstrap] = { scope: :relationship, references: count, preferences: seeds.size }
        if conversation_id && @registry
          summary[:pending_actions] = @registry.pending_actions(
            identity: identity, conversation_id: conversation_id, context_key: profile.context[:key],
            generation: state[:generation]
          )
        end
        log.debug do
          "[gaia] action=mind_report scope=#{profile.context[:key]} observations=#{summary[:observations]} " \
            "goals=#{summary[:goals].size} concepts=#{summary[:concepts].size} references=#{count}"
        end
        summary.merge(activity: activity_for(identity: identity, state: state, profile: profile, report: summary,
                                             runtime: runtime))
      end

      def partner_scope(identity:, **)
        @store.partner_scope(identity: identity)
      end

      def decide(identity:, task:, project: nil, options: nil, methods: nil, **)
        unless Legion::Gaia::Mind::Store.valid_id?(value: task.to_s) && valid_project?(project)
          return abstain(:invalid_scope)
        end
        return abstain(:invalid_options) unless [options, methods].compact.all?(Array)

        state = @store.read(identity: identity)
        return abstain(:unfamiliar) unless state

        profile = experience(state, project)
        return abstain(:project_capacity) unless profile

        unless Legion::Extensions::Agentic::Language::PartnerSignals::DOMAINS.include?(task.to_s)
          decision = profile.partnership.decision(task: task.to_s, options: options, methods: methods)
          log.debug do
            "[gaia] action=decide scope=#{profile.context[:key]} source=initiative status=#{decision[:status]} " \
              "reason=#{decision[:reason]} goal_id=#{decision[:goal_id]} stage=#{decision[:stage]}"
          end
          return decision
        end

        profile.decide(task: task.to_s, options: options, methods: methods&.map(&:to_s))
      end

      # Trusted local check adapters supply these facts. Do not count provider
      # completion or human approval as proof of technical correctness.
      def record_method_outcome(identity:, task:, focus:, method:, success:, evidence_id:, project: nil, **metadata)
        unless verified_evidence?(metadata)
          log.warn('[gaia] action=record_method_outcome status=rejected reason=unverified')
          return { recorded: false, reason: :unverified }
        end

        valid = Legion::Extensions::Agentic::Language::PartnerSignals::DOMAINS.include?(task.to_s) &&
                Legion::Extensions::Agentic::Language::PartnerSignals::FOCI.key?(focus.to_s) &&
                Legion::Gaia::Mind::Preparation::METHODS.key?(method.to_s) && [true, false].include?(success) &&
                Legion::Gaia::Mind::Store.valid_id?(value: evidence_id) && valid_project?(project)
        unless valid
          log.warn('[gaia] action=record_method_outcome status=rejected reason=invalid_outcome')
          return { recorded: false, reason: :invalid_outcome }
        end

        result = @store.update(identity: identity, event: ['verification', evidence_id]) do |state, token|
          next { recorded: false, reason: :unfamiliar } if state[:observations].zero?

          profile = experience(state, project)
          next { recorded: false, reason: :project_capacity } unless profile

          event = { id: token, task: task.to_s, focus: focus.to_s, method: method.to_s, success: success,
                    source: 'verified', at: Time.now.to_f }
          profile.agenda.record_outcome(event: event)
        end
        message = "[gaia] action=record_method_outcome task=#{task} focus=#{focus} method=#{method} " \
                  "success=#{success} evidence_id=#{evidence_id} recorded=#{result[:recorded]} " \
                  "reason=#{result[:reason]} goal_id=#{result.dig(:selected_goal, :id)}"
        result[:recorded] || result[:reason] == :duplicate ? log.info(message) : log.warn(message)
        result
      end

      def record_goal_feedback(identity:, goal_id:, outcome:, evidence_id:, project: nil, confirm: false, **)
        if outcome.to_s == 'forgotten' && confirm != true
          log.warn('[gaia] action=record_goal_feedback status=rejected reason=confirmation_required')
          return { recorded: false, reason: :confirmation_required }
        end

        outcomes = FEEDBACK | Legion::Extensions::Agentic::Executive::GoalManagement::Initiative::GOAL_OUTCOMES
        valid = outcomes.include?(outcome.to_s) &&
                Legion::Gaia::Mind::Store.valid_id?(value: evidence_id) &&
                Legion::Gaia::Mind::Store.valid_id?(value: goal_id)
        unless valid && valid_project?(project)
          log.warn('[gaia] action=record_goal_feedback status=rejected reason=invalid_feedback')
          return { recorded: false, reason: :invalid_feedback }
        end

        receipt = @store.feedback(identity: identity, kind: 'goal', evidence_id: evidence_id,
                                  outcome: outcome, confirm: confirm, project: project) do |state, token|
          profile = experience(state, project)
          next { recorded: false, reason: :project_capacity } unless profile

          result = profile.partnership.record_feedback(goal_id: goal_id, outcome: outcome.to_s, token: token)
          next result if result[:recorded] || !FEEDBACK.include?(outcome.to_s)

          profile.agenda.conclude(goal_id: goal_id, kind: outcome.to_s, token: token)
        end
        message = "[gaia] action=record_goal_feedback goal_id=#{goal_id} outcome=#{outcome} " \
                  "evidence_id=#{evidence_id} recorded=#{receipt[:recorded]} reason=#{receipt[:reason]}"
        receipt[:recorded] || receipt[:reason] == :duplicate ? log.info(message) : log.warn(message)
        receipt
      end

      def prepare_next(operation: nil, **)
        Legion::Extensions::Agentic::Executive::GoalManagement::WorkCycle.prepare_next(
          store: @store, agenda: Legion::Gaia::Mind::Agenda.method(:new),
          render: Legion::Gaia::Mind::Preparation.method(:build), operation: operation
        )
      end

      def erase!(identity:, **)
        result = @store.erase!(identity: identity)
        log.info { "[gaia] action=erase_mind erased=#{result[:erased]} observations=#{result[:observations]}" }
        result
      ensure
        discard_turns(identity: identity)
        forget_references(identity)
      end

      private

      def current_turn?(state:, turn:, **)
        return false unless state && turn && state[:generation] == turn[:generation]

        context = state[:contexts].find { |row| row[:key] == turn[:key] }
        context && context[:work_epoch] == turn[:work_epoch] && state[:observations] >= turn[:observations]
      end

      def experience(state, project, references: method(:references_for))
        # A lower quota applies to new projects only. Existing scopes keep
        # their exact keys and remain available for corrections and erasure.
        if project
          key = @store.digest(parts: ['project', project])
          keys = state[:contexts].map { |context| context[:key] } - [Legion::Gaia::Mind::Experience::GLOBAL]
          return if !keys.include?(key) && keys.size >= Legion::Settings[:gaia][:learning][:context][:max_projects]
        end

        Legion::Gaia::Mind::Experience.new(store: @store, state: state, key: key, references: references)
      end

      def valid_project?(project)
        project.nil? || Legion::Gaia::Mind::Store.valid_id?(value: project)
      end

      def verified_evidence?(metadata)
        metadata[:source].to_s == 'verified' && metadata[:verified].equal?(true) &&
          metadata.values_at(:internal, :incognito, :replayed, :replay, :generated, :quoted, :forwarded,
                             :document).none?
      end

      def abstain(reason)
        log.debug { "[gaia] action=decide status=abstained reason=#{reason}" }
        { status: :abstained, reason: reason }
      end
    end
  end
end
