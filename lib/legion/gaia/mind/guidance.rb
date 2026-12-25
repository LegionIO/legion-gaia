# frozen_string_literal: true

require 'legion/extensions/agentic/defense/epistemic_vigilance'
require 'legion/extensions/agentic/integration/helpers/answer_context'
require 'legion/extensions/mesh/helpers/preference_profile'
require 'legion/gaia/mind/standing_profile'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Fixed directions and untrusted contextual data travel separately.
      # Only a scoped turn can supply answers, work or human preferences.
      module Guidance
        include Legion::Logging::Helper

        PREFERENCE_TYPES = {
          'verbosity' => :verbosity_adjustment, 'technical_depth' => :verbosity_adjustment,
          'format' => :format_adjustment, 'tone' => :tone_adjustment
        }.freeze

        def guidance(identity:, conversation_id:, exchange_id:, **)
          projection(identity: identity, conversation_id: conversation_id, exchange_id: exchange_id)[:directives]
        end

        # An outstanding proposal from before a later human turn cannot
        # authorize replay. Reuse the same bounded contact cache as projection.
        def latest_request?(identity:, conversation_id:, exchange_id:, context_key:, **)
          key = turn_key(identity, conversation_id, exchange_id)
          turns = @turns.get
          current = turns[key]
          return false unless current && current[:key] == context_key

          turns.none? do |other, row|
            other.first == key.first && row[:conversation] == current[:conversation] &&
              row[:observations] > current[:observations]
          end
        end

        def projection(identity:, conversation_id:, exchange_id:, context_key: nil, same_turn: false, **)
          turn = @turns.get[turn_key(identity, conversation_id, exchange_id)]
          state = @store.read(identity: identity, empty: true)
          return { preferences: [], directives: [] } unless state

          turn = nil unless current_turn?(state: state, turn: turn)
          key = projection_key(state: state, turn: turn, context_key: context_key)
          return unless key

          profile = Legion::Gaia::Mind::Experience.new(store: @store, state:, key:, references: method(:references_for))
          seeds = mesh_preferences(identity)
          partner = profile.partnership
          conversation, task, deferred = turn&.values_at(:conversation, :domain, :interpretation_revision)
          turn = partner.queued_question(turn:, &method(:human_proof)) if deferred
          evidence = partner.recalled(turn:, conversation:)
          preferences, recall = profile.resolve_preferences(turn:, seeds:, recall: evidence[:recall])
                                       .values_at(:preferences, :recall)
          items = answer_context(turn, recall, evidence[:artifacts])
          dialogue = state[:history_epoch] || state[:generation]
          unless items.any? { |item| item[:kind] == 'artifact' }
            if context_key && !turn
              retry_turn = partner.retry_prompt_context(conversation_id: conversation_id, exchange_id: exchange_id)
            end
            prompt = optional_prompt(profile: profile, turn: turn || retry_turn, identity: identity,
                                     conversation_id: conversation_id, dialogue: dialogue)
          end
          items << prompt if prompt
          baseline = @standing_profile.project(store: @store, state:, profile:, conversation_id:, exchange_id:, turn:,
                                               seeds:, artifacts: evidence[:artifacts],
                                               retry_scope: { identity:, context_key:, same_turn: })
          { **baseline, scope: key, dialogue_scope: dialogue, revision: partner.revision(conversation:),
                        deferred:, task:, preferences: as_slots(preferences, identity), items:,
                        standing: as_slots(baseline[:standing], identity),
                        **directions_for(profile, turn, preferences, baseline, items:, recall:) }
        end

        # A standalone history lookup may have no new proposal to read.
        # Reuse the original scope without observing another turn.
        def replay_context(identity:, context_key:, **)
          state = @store.read(identity: identity)
          return unless state && state[:contexts].any? { |ctx| ctx[:key] == context_key }

          profile = Legion::Gaia::Mind::Experience.new(store: @store, state: state, key: context_key)
          standing = profile.preferences(seeds: mesh_preferences(identity))
          data = profile.partnership
          @standing_profile.replay_evidence(store: @store, state: state, profile: profile, standing: standing,
                                            facts: data.standing_facts, artifacts: data.report[:pursuits])
        end

        def preferences(identity:, **)
          state = @store.read(identity: identity, empty: true)
          return [] unless state

          as_slots(experience(state, nil).preferences(seeds: mesh_preferences(identity)), identity)
        end

        # Match the *applied* adjustment in the durable proposal. A correction
        # or thank-you about one method provides no proof that a check passed.
        def grade(identity:, receipt:, reaction:, **)
          return unless reaction && %w[accepted rejected].include?(reaction[:kind])

          source = applied_priority(receipt: receipt, reaction: reaction)
          return unless source

          started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)
          event = ['feedback', receipt.fetch(:advisory_id)]
          result = @store.update(identity: identity, event: event) do |state, token|
            apply_reaction(state, source, reaction[:kind], token)
          end
          elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - started
          log.debug(conv_id: receipt[:conversation_id], exchange_id: receipt[:exchange_id], duration_ms: elapsed) do
            "action=grade_priority advisory_id=#{receipt[:advisory_id]} response_id=#{receipt[:response_id]} " \
              "feedback_id=#{receipt[:feedback_id]} observed_exchange_id=#{receipt.dig(:effects, :exchange)} " \
              "recorded=#{result[:recorded]} changed=#{result[:changed]} reason=#{result[:reason]} " \
              "duration_ms=#{elapsed}"
          end
          result
        end

        private

        def applied_priority(receipt:, reaction:)
          applied_ids = Array(receipt[:adjustment_ids])
          references = Array(receipt.dig(:selected, :adjustments)).select do |source|
            source[:field].to_s == 'partner_priority' && applied_ids.include?(source[:adjustment_id])
          end
          return unless references.one?

          source = references.first
          return if source[:temporary] || reaction[:temporary]

          source if reaction[:focus] == source[:focus] && reaction[:domain] == source[:task]
        end

        # A scoped retry can read only its original project's current evidence.
        def projection_key(state:, turn:, context_key:)
          if context_key
            return unless state[:contexts].any? { |context| context[:key] == context_key }
            return if turn && turn[:key] != context_key
          end
          turn&.dig(:key) || context_key || Legion::Gaia::Mind::Experience::GLOBAL
        end

        def directions_for(profile, turn, preferences, baseline, items:, recall:)
          standing = baseline.fetch(:standing)
          suggestion = @standing_profile.direction(turn: turn, sources: baseline[:replay])
          local = preferences.reject { |domain, row| standing.dig(domain, :value) == row[:value] }
          directions = @standing_profile.directions(preferences: local, types: PREFERENCE_TYPES, lifetime: :turn)
          directions << suggestion if suggestion
          if turn
            decision = profile.decide(task: turn[:domain], turn: turn)
            covered = @standing_profile.covered_question?(decision:, turn:, items:, suggestion:, recall:)
            if decision[:focus] && !covered
              directions.unshift(priority_direction(profile, decision, suggestion:, turn:))
            end
          end
          persistent = @standing_profile.directions(preferences: standing, types: PREFERENCE_TYPES, lifetime: :profile)
          limit = Legion::Settings[:gaia][:learning][:context][:max_directives]
          selected = (directions.compact + persistent).first(limit)
          { directives: selected.map { |direction| direction.merge(scope: profile.context[:key]) },
            recommendations: persistent.first(limit).to_h { |row| [row[:domain], row[:text]] } }
        end

        def optional_prompt(profile:, turn:, identity:, conversation_id:, dialogue:)
          return unless turn
          if turn[:hold_capacity]
            return { kind: 'withdrawal',
                     text: 'The review queue is full. Use is suspended. Review this in owner controls.' }
          end
          if turn[:withdrawal]
            return { kind: 'withdrawal',
                     text: 'Paused. Confirm deletion in owner controls. A chat reply cannot erase this record.' }
          end

          partner = profile.partnership
          transition = partner.milestone(input_id: turn[:input_id])
          return transition if transition&.dig(:kind) == 'graduation'

          question = partner.clarification(turn: turn, conversation: turn[:conversation], imprint: profile.imprint)
          return question if question
          return transition if transition
          return if turn[:clarification]

          Legion::Gaia::ResponseAttribution.growth_prompt(identity: identity, conversation_id: conversation_id,
                                                          context_key: profile.context[:key], dialogue_scope: dialogue)
        end

        def answer_context(turn, recall, artifacts)
          return [] unless turn && !turn[:withdrawal] && recall.any?

          # A related need can explain what matters here. Only a grounded
          # request for the specific work selects the entire verified draft.
          requested = turn[:requested_goal_id]
          work = artifacts.select { |goal| goal[:id] == requested && Array(turn[:relevant_ids]).include?(requested) }
          result = Legion::Extensions::Agentic::Integration::Helpers::AnswerContext.build(
            turn: turn, recall: recall, artifacts: work
          )
          result[:items].select do |item|
            next false if item[:source_ids].include?(turn[:input_id])

            Legion::Extensions::Agentic::Defense::EpistemicVigilance.eligible_result?(text: item[:text])
          end
        end

        def mesh_preferences(identity)
          return [] if @installation && !Legion::Gaia.private_capability?(capability: :mesh)

          runner = @registry&.runner_instances_for(identity: identity)&.dig(:Memory_Traces)
          return [] unless runner

          Legion::Extensions::Mesh::Helpers::PreferenceProfile.effective_preferences(
            owner_id: identity, agent_id: @agent_id, runner: runner
          )
        end

        def as_slots(preferences, identity)
          preferences.values.map do |item|
            { domain: item[:domain], id: item[:id], identity: identity, content: item[:value],
              source: item.fetch(:source, 'explicit') }
          end
        end

        def apply_reaction(state, source, kind, token)
          context = state[:contexts].find { |item| item[:key] == source[:scope] }
          return { recorded: false, reason: :missing_context } unless context

          agenda = Legion::Gaia::Mind::Agenda.new(agent_id: @agent_id, state: state, context: context)
          current = agenda.review(task: source[:task])[:selected]
          unless current && current[:id] == source[:goal_id] && current[:revision] == source[:revision]
            return { recorded: false, reason: :superseded }
          end

          return { recorded: false, reason: :explicit_priority } if current[:explicit]

          signal = { source: 'human', kind: kind, domain: source[:task], focus: source[:focus],
                     id: token, at: Time.now.to_f }
          signal[:goal_id] = current[:id] if kind == 'rejected' && current[:kind] == 'preparation'
          result = agenda.observe(signal: signal)
          { recorded: true, changed: result[:changed], outcome: kind }
        end

        def priority_direction(profile, decision, suggestion:, turn: nil)
          focus = decision[:focus]
          label = Legion::Extensions::Agentic::Language::PartnerSignals::FOCI[focus]
          return unless label

          goal = decision[:goal]
          method = Legion::Gaia::Mind::Preparation::METHODS[decision[:method]]
          # A concrete check already answers a generic verification cue.
          # Retain learned methods and explicit priorities alongside it.
          return if suggestion && focus == 'verification' && decision[:reason] == :current_request && !goal && !method

          prepared = Legion::Gaia::Mind::Preparation.verified_item(context: profile.context, decision: decision)
          return if turn && Legion::Gaia::Mind::Preparation.repeats_request?(turn:, decision:, prepared:)

          pieces = ["Prioritize #{label} for this task."]
          pieces << prepared[:question] if prepared
          pieces << (prepared ? prepared[:first_check] : Legion::Gaia::Mind::Preparation::STEPS.fetch(focus))
          pieces << "When appropriate, #{method}." if method
          pieces << 'Distinguish suggested checks from verified findings.'
          { field: 'partner_priority', task: decision[:task], focus: focus, text: pieces.join(' '),
            scope: profile.context[:key], advisory_type: :partner_hint, lifetime: :turn,
            goal_id: goal&.dig(:id), revision: goal&.dig(:revision),
            temporary: decision[:reason] == :current_request }.compact
        end
      end
    end
  end
end
