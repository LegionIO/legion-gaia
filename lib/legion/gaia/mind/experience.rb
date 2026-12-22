# frozen_string_literal: true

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

        def initialize(store:, state:, project: nil, key: nil, references: nil, **)
          @store = store
          @state = state
          @references = references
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

        def accept(turn:, token:, conversation:, **)
          @state[:observations] += 1
          follow_up.observe(turn: turn, conversation: conversation, token: token)
          turn[:preferences].each { |preference| revise(preference, token) }
          turn[:signals].each_with_index do |signal, i|
            next if signal[:temporary] || %w[exclude question].include?(signal[:kind])
            next if signal[:scope] == 'project' && @context[:key] == GLOBAL
            next if signal[:scope] == 'turn' && !%w[accepted rejected].include?(signal[:kind])

            follow_up.forget!(task: signal[:domain], focus: signal[:focus]) if signal[:veto]
            @agenda.observe(signal: signal.merge(id: "#{token}.#{i}", source: 'human', at: Time.now.to_f))
          end
          { recorded: true, task: turn[:domain], observations: @state[:observations] }
        end

        def partnership(**)
          @partnership ||= Legion::Gaia::Mind::Partnership.new(store: @store, state: @state, context: @context,
                                                               references: @references)
        end

        def preferences(**)
          resolve_preferences(**)[:preferences]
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
          available = options || Legion::Extensions::Agentic::Language::PartnerSignals::FOCI.keys
          choices = available.map(&:to_s) - exclusions
          immediate = Array(turn&.dig(:signals)).sort_by { |item| item[:scope] == 'turn' ? 0 : 1 }.find do |signal|
            signal[:domain] == task && %w[question preference].include?(signal[:kind]) &&
              (signal[:scope] != 'project' || @context[:key] != GLOBAL)
          end
          @agenda.decide(task: task, immediate: immediate&.dig(:focus), methods: methods, options: choices)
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
            capability: @agenda.capabilities, imprint: imprint, anticipations: follow_up.report,
            fingerprint: identity.slice(:observation_count, :maturity, :model),
            personality: session.personality_profile }
        end

        def imprint(**)
          self.class.imprint_for(state: @state)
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

        def active_preparations(plan)
          active = plan[:goals].select { |goal| goal[:status] == 'active' }
          @context[:prepared].select do |item|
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
            item.values_at(:domain, :task) == preference.values_at(:domain, :task)
          end
          return if preference[:operation] == 'revoke' && (preference[:task] || @context[:key] != GLOBAL)

          @context[:preferences] << preference.merge(id: token)
        end
      end
    end
  end
end
