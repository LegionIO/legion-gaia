# frozen_string_literal: true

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
require 'legion/gaia/mind/conversation'
require 'legion/gaia/mind/references'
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
      include Legion::Gaia::Mind::Conversation
      include Legion::Gaia::Mind::References

      FEEDBACK = %w[resolved abandoned disconfirmed].freeze

      def initialize(store:, registry: nil, **)
        @store = store
        @registry = registry
        @agent_id = store.agent_id
        @turns = {}
        @references = {}
        @turn_locks = Array.new(64) { Mutex.new }
      end

      def agent_id(**)
        @agent_id
      end

      # Preserve the order of concurrent teaching turns without holding the
      # database or process-wide tracker lock over a model call.
      def serialize_turn(identity:, **, &)
        @turn_locks[identity.hash % @turn_locks.length].synchronize(&)
      end

      def observe(identity:, conversation_id:, exchange_id:, content:, content_type: :text, project: nil,
                  interpretation: nil, **metadata)
        unless valid_turn?(identity, conversation_id, exchange_id, project)
          return { recorded: false, reason: :invalid_scope }
        end

        key = turn_key(identity, conversation_id, exchange_id)
        turn = nil
        event = ['input', conversation_id, exchange_id]
        replay_key = metadata[:event_key]
        return { recorded: false, reason: :invalid_event_key } unless valid_event_key?(replay_key)

        retry_digest = @store.digest(parts: [project, content]) if replay_key
        result = @store.update(identity: identity, event: event, replay_key: replay_key,
                               retry_digest: retry_digest) do |state, token|
          profile = experience(state, project)
          next { recorded: false, reason: :project_capacity } unless profile

          partner = profile.partnership
          conversation = partner.thread(conversation_id: conversation_id)
          next { recorded: false, reason: :stale_interpretation } if stale_view?(interpretation, partner, conversation)

          epoch = state[:history_epoch]
          dialogue = epoch || state[:generation]
          scope = profile.context[:key]
          delivered = prior_artifacts(identity: identity, conversation: conversation_id, context_key: scope,
                                      reply: metadata[:in_reply_to], dialogue: dialogue)
          insights = interpretation&.dig(:turn)
          turn = parse_turn(content, content_type, metadata, project, insights)
          status = profile.accept(turn: turn, token: token, conversation: conversation)
          learn_conversation(profile, turn, token, conversation, interpretation, delivered)
          status.merge!(history_changed: true, history_scope: state[:history_epoch]) if state[:history_epoch] != epoch
          turn.merge!(key: scope, conversation: conversation, input_id: token)
          status.merge(imprint: profile.imprint, scope: scope, reaction: turn[:reaction], dialogue_scope: dialogue,
                       interpreted: interpretation&.dig(:status) == :interpreted,
                       target_domains: turn[:preferences].map { |preference| preference[:domain] })
        end
        cache_turn(identity, key, turn, result) if result[:recorded]
        result
      end

      def report(identity:, project: nil, **)
        return { available: false, reason: :invalid_scope } unless valid_project?(project)

        state = @store.read(identity: identity, empty: true)
        return { available: false, reason: :identity_blocked } unless state

        seeds = mesh_preferences(identity)
        return { available: false, reason: :unfamiliar } if state[:observations].zero? && seeds.empty?

        profile = experience(state, project)
        return { available: false, reason: :project_capacity } unless profile

        profile.report(seeds: seeds).merge(profile.partnership.report)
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
          return profile.partnership.decision(task: task.to_s, options: options, methods: methods)
        end

        profile.decide(task: task.to_s, options: options, methods: methods&.map(&:to_s))
      end

      # Trusted local check adapters supply these facts. Do not count provider
      # completion or human approval as proof of technical correctness.
      def record_method_outcome(identity:, task:, focus:, method:, success:, evidence_id:, project: nil, **metadata)
        return { recorded: false, reason: :unverified } unless verified_evidence?(metadata)

        valid = Legion::Extensions::Agentic::Language::PartnerSignals::DOMAINS.include?(task.to_s) &&
                Legion::Extensions::Agentic::Language::PartnerSignals::FOCI.key?(focus.to_s) &&
                Legion::Gaia::Mind::Preparation::METHODS.key?(method.to_s) && [true, false].include?(success) &&
                Legion::Gaia::Mind::Store.valid_id?(value: evidence_id) && valid_project?(project)
        return { recorded: false, reason: :invalid_outcome } unless valid

        @store.update(identity: identity, event: ['verification', evidence_id]) do |state, token|
          next { recorded: false, reason: :unfamiliar } if state[:observations].zero?

          profile = experience(state, project)
          next { recorded: false, reason: :project_capacity } unless profile

          event = { id: token, task: task.to_s, focus: focus.to_s, method: method.to_s, success: success,
                    source: 'verified', at: Time.now.to_f }
          profile.agenda.record_outcome(event: event)
        end
      end

      def record_goal_feedback(identity:, goal_id:, outcome:, evidence_id:, project: nil, confirm: false, **)
        return { recorded: false, reason: :confirmation_required } if outcome.to_s == 'forgotten' && confirm != true

        outcomes = FEEDBACK | Legion::Extensions::Agentic::Executive::GoalManagement::Initiative::GOAL_OUTCOMES
        valid = outcomes.include?(outcome.to_s) &&
                Legion::Gaia::Mind::Store.valid_id?(value: evidence_id) &&
                Legion::Gaia::Mind::Store.valid_id?(value: goal_id)
        return { recorded: false, reason: :invalid_feedback } unless valid && valid_project?(project)

        @store.update(identity: identity, event: ['goal', evidence_id]) do |state, token|
          profile = experience(state, project)
          next { recorded: false, reason: :project_capacity } unless profile

          result = profile.partnership.record_feedback(goal_id: goal_id, outcome: outcome.to_s, token: token)
          next result if result[:recorded] || !FEEDBACK.include?(outcome.to_s)

          profile.agenda.conclude(goal_id: goal_id, kind: outcome.to_s, token: token)
        end
      end

      def prepare_next(**)
        Legion::Extensions::Agentic::Executive::GoalManagement::WorkCycle.prepare_next(
          store: @store, agenda: Legion::Gaia::Mind::Agenda.method(:new),
          render: Legion::Gaia::Mind::Preparation.method(:build)
        )
      end

      def erase!(identity:, **)
        discard_turns(identity)
        forget_references(identity)
        @store.erase!(identity: identity)
      end

      private

      def valid_turn?(identity, conversation, exchange, project)
        valid_project?(project) &&
          [identity, conversation, exchange].all? { |id| Legion::Gaia::Mind::Store.valid_id?(value: id) }
      end

      def cache_turn(identity, key, turn, result)
        discard_turns(identity) if result[:history_changed]
        @turns[key] = turn
        limit = Legion::Settings[:gaia][:tick][:signal_capacity]
        (@turns.size - limit).times { @turns.shift }
      end

      def prior_artifacts(identity:, conversation:, context_key:, reply:, dialogue:)
        return [] unless Legion::Gaia::Mind::Store.valid_id?(value: reply)

        Legion::Gaia::ResponseAttribution.delivered_goals(
          identity: identity, conversation_id: conversation, response_id: reply,
          context_key: context_key, dialogue_scope: dialogue
        )
      end

      def turn_key(identity, conversation, exchange)
        [@store.owner_key(identity: identity), @store.digest(parts: [conversation, exchange])]
      end

      def experience(state, project)
        # A lower quota applies to new projects only. Existing scopes keep
        # their exact keys and remain available for corrections and erasure.
        if project
          key = @store.digest(parts: ['project', project])
          keys = state[:contexts].map { |context| context[:key] } - [Legion::Gaia::Mind::Experience::GLOBAL]
          return if !keys.include?(key) && keys.size >= Legion::Settings[:gaia][:learning][:context][:max_projects]
        end

        Legion::Gaia::Mind::Experience.new(store: @store, state: state, key: key, references: method(:references_for))
      end

      def valid_project?(project)
        project.nil? || Legion::Gaia::Mind::Store.valid_id?(value: project)
      end

      def verified_evidence?(metadata)
        metadata.fetch(:source, 'verified').to_s == 'verified' && metadata.fetch(:verified, true) == true &&
          metadata.values_at(:internal, :incognito, :replayed, :replay, :generated, :quoted).none?
      end

      def parse_turn(content, content_type, metadata, project, insights)
        parsed = Legion::Extensions::Agentic::Language.partner_signals(
          content: content, content_type: content_type, source_type: :human_direct,
          **metadata.slice(:domain, :role, :quoted, :forwarded, :document, :tool_call_id, :tool_result, :replayed)
        )
        parsed = combine(parsed, insights)
        parsed[:preferences].reject! { |pref| pref[:scope] == 'project' && project.nil? }
        limits = Legion::Settings[:extensions][:agentic][:language][:partner]
        size = [limits[:max_signal_bytes], limits[:max_input_bytes]].min
        parsed[:routing_only] = !content.is_a?(String) || content.bytesize > size || content.match?(/[\r\n:`]/)
        references = metadata.values_at(:in_reply_to, :advisory_id, :response_exchange_id)
        if references.any? { |ref| !ref.to_s.strip.empty? }
          paired, standalone = parsed[:signals].partition do |signal|
            !signal[:veto] && %w[accepted rejected].include?(signal[:kind])
          end
          parsed[:signals] = standalone
          parsed[:reaction] = paired.first if paired.one?
        end
        parsed
      end

      def abstain(reason)
        { status: :abstained, reason: reason }
      end
    end
  end
end
