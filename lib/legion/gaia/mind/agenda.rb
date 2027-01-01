# frozen_string_literal: true

require 'legion/gaia/mind/future_records'

require 'legion/extensions/agentic/executive/goal_management'
require 'legion/extensions/agentic/learning/preference_learning/helpers/strategy_choice'
require 'legion/extensions/agentic/language/partner_signals'
require 'legion/extensions/agentic/self/session'
require 'legion/extensions/agentic/social/task_evidence'
require 'legion/extensions/mind_growth/runners/analyzer'
require 'legion/gaia/mind/follow_up'
require 'legion/gaia/mind/reasons'
require 'legion/gaia/mind/release_check'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # A view over one stored context. Executive owns goal transitions; it
      # never sees a prompt, a task dispatcher or the person's real identifier.
      class Agenda
        include Legion::Logging::Helper

        OPEN = %w[active proposed blocked].freeze

        def initialize(agent_id:, state:, context:, store: nil, **)
          @agent = agent_id
          @state = state
          @context = context
          @store = store
        end

        def review(signals: [], task: nil, **selection)
          result = deliberate(signals: signals, task: task, **selection.slice(:preferred_focus))
          if result[:changed]
            @context[:agenda] = result[:snapshot]
            invalidate_preparations(result[:goals])
          end
          plan = current_plan(result, task)
          if result[:changed] || signals.any?
            log.debug do
              "[gaia] action=stage_agenda scope=#{@context[:key]} changed=#{result[:changed]} " \
                "signals=#{signals.size} goals=#{plan[:goals].size} selected=#{plan.dig(:selected, :id)} " \
                "kind=#{plan.dig(:selected, :kind)} pending=#{@context[:pending]}"
            end
          end
          plan
        end

        def observe(signal:, **)
          @context.delete(:dream_narrations) if revised_priority?(signal: signal)
          forget_choices(signal) if signal[:veto] || %w[revoked preference].include?(signal[:kind])
          if !signal[:veto] && %w[accepted rejected].include?(signal[:kind])
            remember_choice(signal)
            ranked = Legion::Extensions::Agentic::Learning::PreferenceLearning::Helpers::StrategyChoice.choose(
              task: signal[:domain], options: Legion::Extensions::Agentic::Language::PartnerSignals::FOCI.keys,
              evidence: task_choices(task: signal[:domain])
            )
            return review(signals: [signal], preferred_focus: ranked[:choice])
          end
          review(signals: [signal])
        end

        def conclude(goal_id:, kind:, token:, **)
          goal = review[:goals].find { |g| g[:id] == goal_id && OPEN.include?(g[:status]) }
          return { recorded: false, reason: :unknown_goal } unless goal

          closing = { kind: kind, goal_id: goal_id, id: token, source: 'human', at: Time.now.to_f }
          result = review(signals: [closing])
          closed = result[:goals].find { |g| g[:id] == goal_id && g[:closed_by] == token }
          return { recorded: false, reason: :unchanged } unless result[:changed] && closed

          forget_choices(goal) if goal[:kind] == 'preparation'
          @context.delete(:dream_narrations)
          { recorded: true, goal: closed }
        end

        def record_outcome(event:, **)
          outcomes = @context[:outcomes]
          outcomes << event
          outcomes.shift if outcomes.size > Legion::Gaia::Settings::MIND_RECORD_LIMIT
          recent = outcomes.last(Legion::Settings[:gaia][:learning][:evidence][:max_outcomes])
          candidate = Legion::Extensions::MindGrowth::Runners::Analyzer.recommend_practice(
            task: event[:task], outcomes: recent, now: Time.now.to_f, consumed_ids: @context[:consumed]
          )[:candidate]

          signals = practice_signals(candidate)
          if event[:success]
            signals << event.slice(:id, :focus, :method, :at).merge(
              kind: 'success', domain: event[:task], source: 'verified'
            )
          end

          result = review(signals: signals, task: event[:task])
          Legion::Gaia::Mind::FutureRecords.retire_legacy!(rows: @context[:prepared], event:)
          @context[:pending] = true if result.dig(:selected, :focus) == event[:focus]
          log.debug do
            "[gaia] action=stage_outcome scope=#{@context[:key]} success=#{event[:success]} " \
              "practice=#{!candidate.nil?} selected=#{result.dig(:selected, :id)}"
          end
          { recorded: true, selected_goal: result[:selected], practice: candidate }
        end

        def decide(task:, options: nil, methods: nil, immediate: nil, **)
          available = Legion::Extensions::Agentic::Language::PartnerSignals::FOCI.keys
          choices = options ? options.map(&:to_s) & available : available
          agenda = review(task: task)
          choices -= agenda[:vetoes].filter_map { |veto| veto[:focus] if veto[:domain] == task }
          goal = agenda[:selected]
          policy = Legion::Settings[:gaia][:learning][:evidence]
          learned = Legion::Extensions::Agentic::Learning::PreferenceLearning::Helpers::StrategyChoice.choose(
            task: task, options: choices, evidence: task_choices(task: task)
          )
          focus, reason, ids = priority(immediate, goal, learned, choices)
          method, scores, evidence_ids = method_choice(task, focus, methods, policy)
          decision = {
            task: task, focus: focus, method: method, reason: reason, evidence_ids: ids,
            method_evidence_ids: evidence_ids, status: focus ? :chosen : :abstained, scores: scores,
            choice: learned.slice(:reason, :confidence), goal: goal && goal[:focus] == focus ? goal : nil
          }.compact
          decision.merge(reasons: Legion::Gaia::Mind::Reasons.explain(decision: decision))
        end

        # Revocable measurements inform only the current decision. A temporary
        # grant may not create permanent practice goals or mark human benefit.
        def method_outcomes(**)
          recent = @context[:outcomes]
          if @store && @context[:release_measurements]
            partner = Legion::Gaia::Mind::Partnership.new(store: @store, state: @state, context: @context)
            checked = Legion::Gaia::Mind::ReleaseCheck.eligible(
              records: @context[:release_measurements], store: @store, scope: partner.reference_scope
            )
            recent = (recent + checked).sort_by { |event| event[:at] }
          end
          recent.last(Legion::Settings[:gaia][:learning][:evidence][:max_outcomes])
        end

        def capabilities(**)
          method_outcomes.group_by { |event| event[:task] }.transform_values do |events|
            Legion::Extensions::Agentic::Self.method_competence(outcomes: events)
          end
        end

        private

        def revised_priority?(signal:, **)
          return true if signal[:veto] || %w[rejected revoked].include?(signal[:kind])
          return false unless signal[:kind] == 'preference'

          Array(@context.dig(:agenda, :goals)).any? do |goal|
            OPEN.include?(goal[:status]) && goal[:domain] == signal[:domain] && goal[:focus] != signal[:focus]
          end
        end

        # An open inquiry reflects a forecast made under an earlier policy.
        # Rank eligible alternatives on a copy. A settings change is neither
        # a human withdrawal nor a failed forecast and must not close the goal.
        def current_plan(plan, task)
          inquiries = plan[:goals].select do |goal|
            goal[:kind] == 'inquiry' && OPEN.include?(goal[:status]) && goal[:evidence_ids].first.start_with?('next.')
          end
          return plan if inquiries.empty?

          learner = Legion::Gaia::Mind::FollowUp.new(context: @context, agenda: self)
          paused = inquiries.reject { |goal| learner.supports?(task: goal[:domain], focus: goal[:focus]) }
          return plan if paused.empty?

          ids = paused.map { |goal| goal[:id] }
          original = plan[:snapshot]
          eligible = original[:goals].reject { |goal| ids.include?(goal[:id]) }
          live = deliberate(signals: [], task: task, snapshot: original.merge(goals: eligible))
          visible = live[:goals] + paused.map { |goal| goal.merge(status: 'blocked') }
          plan.merge(goals: visible, selected: live[:selected])
        end

        def deliberate(signals:, task:, snapshot: @context[:agenda], **selection)
          Legion::Extensions::Agentic::Executive::GoalManagement.deliberate(
            agent_id: @agent, identity: @state.fetch(:owner), domain: task, signals: signals,
            generation: "#{@state.fetch(:generation)}:#{@context.fetch(:key)}", snapshot: snapshot, **selection
          )
        rescue Legion::Extensions::Agentic::Executive::GoalManagement::InvalidSnapshot
          raise Legion::Gaia::Mind::Store::InvalidSnapshot, 'invalid goal state', cause: nil
        end

        def practice_signals(candidate)
          return [] unless candidate

          ids = candidate[:evidence_ids]
          @context[:consumed] = (@context[:consumed] + ids).uniq.last(Legion::Gaia::Settings::MIND_RECORD_LIMIT)
          ids.map do |id|
            { id: id, kind: 'skill_gap', domain: candidate[:task], focus: candidate[:focus],
              method: candidate[:target], source: 'verified', at: candidate[:latest_at] }
          end
        end

        def priority(immediate, goal, learned, choices)
          return [immediate, :current_request, []] if immediate && choices.include?(immediate)

          if goal && choices.include?(goal[:focus])
            return [goal[:focus], :explicit_priority, goal[:evidence_ids]] if goal[:explicit]
            return [goal[:focus], goal[:kind].to_sym, goal[:evidence_ids]] if goal[:kind] != 'preparation'
          end
          if learned[:choice] && goal && goal[:focus] == learned[:choice]
            return [learned[:choice], :observed_choices, learned[:evidence_ids]]
          end

          [nil, :insufficient_evidence, []]
        end

        def method_choice(task, focus, methods, policy)
          return [nil, {}, []] unless focus

          events = method_outcomes.select do |row|
            row[:task] == task && row[:focus] == focus && (!methods || methods.include?(row[:method]))
          end
          evidence = []
          scores = Legion::Extensions::Agentic::Self.method_competence(outcomes: events) do |event|
            evidence << event.fetch(:id)
          end
          candidates = scores.select do |_, score|
            score[:attempts] >= policy[:min_attempts] && score[:competence] > policy[:min_competence]
          end
          best = candidates.values.map { |score| score[:competence] }.max
          leaders = candidates.select { |_, score| score[:competence] == best }
          log.debug do
            "[gaia] action=select_method scope=#{@context[:key]} outcomes=#{events.size} " \
              "eligible=#{candidates.size} leaders=#{leaders.size} selected=#{leaders.one?}"
          end
          [leaders.one? ? leaders.keys.first : nil, scores, evidence]
        end

        def task_choices(task:)
          Legion::Extensions::Agentic::Social::TaskEvidence.choices(
            task: task, records: @context[:choices]
          ).last(Legion::Settings[:gaia][:learning][:evidence][:max_choices])
        end

        def remember_choice(signal)
          row = { id: signal[:id], task: signal[:domain], source: 'human' }
          if signal[:alternative] && signal[:kind] == 'accepted'
            row.merge!(winner: signal[:focus], loser: signal[:alternative])
          else
            row.merge!(action: signal[:focus], outcome: signal[:kind])
          end
          choices = @context[:choices]
          choices << row
          choices.shift if choices.size > Legion::Gaia::Settings::MIND_RECORD_LIMIT
        end

        def forget_choices(signal)
          @context[:choices].reject! do |row|
            next false unless row[:task] == signal[:domain]

            !signal[:focus] || row.values_at(:action, :winner).include?(signal[:focus])
          end
        end

        def invalidate_preparations(goals)
          active = goals.select { |goal| goal[:status] == 'active' }
          supported = lambda do |item|
            next true if Legion::Gaia::Mind::FutureRecords.version_two?(row: item)

            active.any? { |goal| goal[:id] == item[:goal_id] && goal[:revision] == item[:revision] }
          end
          @context[:prepared].select!(&supported)
          check = @context[:pending_release_check]
          @context.delete(:pending_release_check) if check && !supported.call(check)
          @context[:pending] = @context.key?(:pending_release_check) || active.any? do |goal|
            @context[:prepared].none? { |item| item[:goal_id] == goal[:id] }
          end
        end
      end
    end
  end
end
