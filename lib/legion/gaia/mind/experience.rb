# frozen_string_literal: true

require 'legion/gaia/mind/future_records'

require 'legion/extensions/agentic/language/partner_signals'
require 'legion/extensions/mesh/helpers/preference_profile'
require 'legion/extensions/coldstart/helpers/imprint'
require 'legion/gaia/mind/agenda'
require 'legion/gaia/mind/follow_up'
require 'legion/gaia/mind/partnership'
require 'legion/gaia/mind/store'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # A single transaction's view of one human in one optional project.
      class Experience
        include Legion::Logging::Helper

        GLOBAL = 'global'

        attr_reader :pending_forecast

        def initialize(store:, state:, project: nil, key: nil, references: nil, subjects: nil, **)
          @store = store
          @state = state
          @references = references
          @subjects = subjects
          scope = key || (project.nil? ? GLOBAL : store.digest(parts: ['project', project]))
          @context = find_context(scope) || new_context(scope)
          @agenda = Legion::Gaia::Mind::Agenda.new(agent_id: store.agent_id, state: state, context: @context,
                                                   store: store)
        end

        def agenda(**)
          @agenda
        end

        def context(**)
          @context
        end

        # Preferences and choices are edited in place. The Memory and Executive
        # reducers replace their snapshots. Ignore contact counts, replay markers
        # and mentions of an existing fact when reporting what this turn taught us.
        def partner_evidence(**)
          {
            preferences: @context[:preferences].dup,
            choices: @context[:choices].dup,
            priorities: Array(@context.dig(:agenda, :goals)),
            vetoes: Array(@context.dig(:agenda, :vetoes)),
            concepts: Array(@context.dig(:knowledge, :entries)),
            feedback: @partnership&.benefit_token,
            anticipations: @context[:episodes]&.last&.dig(:id)
          }
        end

        def evidence_changes(previous:, **)
          partner_evidence.filter_map { |field, value| field if value != previous.fetch(field) }
        end

        def accept(turn:, token:, conversation:, awaiting_review: false, received_at: nil, **)
          @state[:observations] += 1
          @pending_forecast = follow_up.observe(turn: turn, conversation: conversation, token: token,
                                                awaiting_review: awaiting_review, received_at: received_at)
          apply_choices(turn: turn, token: token)
          { recorded: true, task: turn[:domain], observations: @state[:observations] }
        end

        # A reviewed addition shares the original evidence token. Its agenda
        # entries follow the positions already used by the typed signals.
        def apply_choices(turn:, token:, offset: 0, forecast: nil, **)
          follow_up.complete(turn: turn, token: token, pending: forecast) if forecast
          log.debug do
            "[gaia] action=stage_choices scope=#{@context[:key]} event_id=#{token} offset=#{offset} " \
              "preferences=#{turn[:preferences].size} signals=#{turn[:signals].size}"
          end
          turn[:preferences].each { |preference| revise(preference, token) }
          turn[:signals].each_with_index do |signal, i|
            next if signal[:temporary] || %w[exclude question].include?(signal[:kind])
            next if signal[:scope] == 'project' && @context[:key] == GLOBAL
            next if signal[:scope] == 'turn' && !%w[accepted rejected].include?(signal[:kind])

            follow_up.forget!(task: signal[:domain], focus: signal[:focus]) if signal[:veto]
            @agenda.observe(signal: signal.merge(id: "#{token}.#{offset + i}", source: 'human', at: Time.now.to_f))
          end
        end

        def partnership(**)
          @partnership ||= Legion::Gaia::Mind::Partnership.new(store: @store, state: @state, context: @context,
                                                               references: @references, subjects: @subjects)
        end

        def preferences(**)
          resolve_preferences(**)[:preferences]
        end

        # A general style change can only retire an existing choice in this
        # context. Inherited defaults and pending withdrawals are not targets.
        def revocable_preference?(turn:, receipt:, token:, **)
          return false unless receipt[:preferences] == [] && receipt[:signals] == []
          return false unless receipt[:revision] == partnership.revision(conversation: receipt[:conversation])
          return false unless standalone_revocation?(turn: turn)

          preference = turn[:preferences].first
          scope = @context[:key] == GLOBAL ? 'standing' : 'project'
          return false unless preference[:scope] == scope

          targets = @context[:preferences].select do |row|
            row.values_at(:domain, :task) == preference.values_at(:domain, :task)
          end
          return false unless targets.one?

          target = targets.first
          target[:operation] == 'set' && target[:id] != token && target[:scope] == scope &&
            partnership.visible_preferences.include?(target)
        end

        def resolve_preferences(turn: nil, seeds: [], recall: [], **)
          defaults = find_context(GLOBAL)
          entries = [defaults, @context].compact.uniq.flat_map do |scope|
            source = Legion::Gaia::Mind::Partnership.new(store: @store, state: @state, context: scope)
            active = source.visible_preferences
            base = active.reject { |item| item[:task] }
            task = active.select { |item| item[:task] && item[:task] == turn&.dig(:domain) }
            base + task
          end
          Array(turn&.dig(:preferences)).each do |item|
            entries << item if item[:scope] == 'turn' && (!item[:task] || item[:task] == turn[:domain])
          end
          Legion::Extensions::Mesh::Helpers::PreferenceProfile.for_turn(seeds: seeds, entries: entries, recall: recall)
        end

        def decide(task:, turn: nil, options: nil, methods: nil, **)
          exclusions = Array(turn&.dig(:signals)).filter_map do |signal|
            signal[:focus] if signal[:kind] == 'exclude' && signal[:domain] == task
          end
          exclusions.concat(Array(turn&.dig(:disputed_focus, task)))
          available = options || Legion::Extensions::Agentic::Language::PartnerSignals::FOCI.keys
          choices = available.map(&:to_s) - exclusions
          immediate = Array(turn&.dig(:signals)).sort_by { |item| item[:scope] == 'turn' ? 0 : 1 }.find do |signal|
            signal[:domain] == task && %w[question preference].include?(signal[:kind]) &&
              (signal[:scope] != 'project' || @context[:key] != GLOBAL)
          end
          decision = @agenda.decide(task: task, immediate: immediate&.dig(:focus), methods: methods, options: choices)
          log.debug do
            "[gaia] action=decide scope=#{@context[:key]} task=#{task} status=#{decision[:status]} " \
              "reason=#{decision[:reason]} focus=#{decision[:focus]} method=#{decision[:method]} " \
              "options=#{choices.size} exclusions=#{exclusions.size} evidence=#{decision[:evidence_ids].size}"
          end
          decision
        end

        def session(**)
          @session ||= begin
            result = Legion::Extensions::Agentic::Self.session(agent_id: @store.agent_id, identity: @state[:owner])
            result.restore(snapshot: @state[:self]) if @state[:self]
            result
          end
        rescue Legion::Extensions::Agentic::Self::InvalidSnapshot
          raise Legion::Gaia::Mind::Store::InvalidSnapshot, 'invalid self state', cause: nil
        end

        def learn_tick(results:, measurements:, **)
          observed = session.observe_tick(tick_results: results, observations: measurements)
          session.reflect(tick_results: results)
          @state[:self] = session.snapshot
          log.debug do
            "[gaia] action=stage_tick scope=#{@context[:key]} measurements=#{measurements.size} " \
              "observations=#{observed.dig(:identity, :observation_count)}"
          end
          observed
        end

        def report(seeds: [], **)
          plan = @agenda.review
          identity = session.identity_status
          decision = @agenda.decide(task: plan[:selected][:domain]) if plan[:selected]
          { available: true, storage: 'local_sqlite', observations: @state[:observations],
            preferences: preferences(seeds: seeds).transform_values { |v| v[:value] },
            task_preferences: partnership.visible_preferences.select { |item| item[:task] }.map do |item|
              item.slice(:domain, :task, :value)
            end,
            goals: plan[:goals], selected_goal: plan[:selected],
            decision: decision&.except(:goal),
            vetoes: plan[:vetoes], preparations: active_preparations(plan),
            capability: @agenda.capabilities, imprint: self.class.imprint_for(state: @state),
            anticipations: follow_up.report,
            fingerprint: identity.slice(:observation_count, :maturity, :model),
            personality: session.personality_profile }
        end

        class << self
          include Legion::Logging::Helper

          def imprint_for(state:, **)
            imprint = Legion::Extensions::Coldstart::Helpers::Imprint.relationship(
              started_at: Time.at(state[:created_at]).utc, observations_count: state[:observations]
            )
            return imprint if Legion::Settings[:extensions][:coldstart][:enabled] == true

            imprint.merge(active: false, multiplier: 1.0, calibration_state: :disabled)
          end
        end

        private

        def standalone_revocation?(turn:)
          return false unless turn[:preferences].one? && turn[:signals].empty? && turn[:concepts].empty?
          return false unless Array(turn[:relevant_ids]).empty?
          return false unless (turn.keys - %i[domain topic cues relevant_ids preferences signals concepts]).empty?

          item = turn[:preferences].first
          item[:operation] == 'revoke' && item.key?(:value) && item[:value].nil? &&
            (item.keys - %i[domain value task operation scope]).empty?
        end

        def active_preparations(plan)
          active = plan[:goals].select { |goal| goal[:status] == 'active' }
          @context[:prepared].select do |item|
            next false if Legion::Gaia::Mind::FutureRecords.version_two?(row: item)

            next false unless active.any? { |goal| goal[:id] == item[:goal_id] && goal[:revision] == item[:revision] }
            next true unless @context[:release_measurements] && item[:task] == 'release_review'

            decision = @agenda.decide(task: item[:task])
            Legion::Gaia::Mind::Preparation.verified_item(context: @context, decision: decision) == item
          end
        end

        def follow_up
          @follow_up ||= Legion::Gaia::Mind::FollowUp.new(context: @context, agenda: @agenda)
        end

        def find_context(key)
          @state[:contexts].find { |scope| scope[:key] == key }
        end

        def new_context(key)
          context = { key: key, preferences: [], choices: [], outcomes: [], consumed: [], prepared: [], pending: false }
          @state[:contexts] << context
          context
        end

        def revise(preference, token)
          return if preference[:scope] == 'turn'
          return if preference[:scope] == 'project' && @context[:key] == GLOBAL

          @context[:preferences].reject! do |item|
            next false unless item.values_at(:domain, :task) == preference.values_at(:domain, :task)

            if item.values_at(:operation, :value) != preference.values_at(:operation, :value)
              contexts = @context[:key] == GLOBAL ? @state[:contexts] : [@context]
              contexts.each { |row| row.delete(:dream_narrations) }
            end
            true
          end
          return if preference[:operation] == 'revoke' && (preference[:task] || @context[:key] != GLOBAL)

          @context[:preferences] << preference.merge(id: token)
        end
      end
    end
  end
end
