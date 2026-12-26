# frozen_string_literal: true

require 'legion/extensions/agentic/inference/forecast_evaluation'
require 'legion/extensions/agentic/inference/settings'
require 'legion/extensions/agentic/learning/settings'
require 'legion/extensions/agentic/learning/runners/forecast'
require 'legion/extensions/mind_growth/runners/analyzer'
require 'legion/gaia/runner_host'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Predict an *unasked* follow-up, independently of explicit standing requests.
      # One episode = a recognizable task and the next human question, in that
      # order, in the same thread. If there is no question, there is no grade.
      class FollowUp
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        def initialize(context:, agenda:, **)
          @agenda = agenda
          @forecaster = Legion::Gaia::RunnerHost.new(
            runner_module: Legion::Extensions::Agentic::Learning::Runners::Forecast
          )
          @threads = context[:threads] ||= []
          @episodes = context[:episodes] ||= []
        end

        # Literal routing excludes delimiters. A reviewed signal or a fact
        # accepted by Memory on this exact event can establish a topic.
        # An unsupported domain prediction alone cannot start a forecast.
        def self.reviewed_prose!(profile:, turn:, token:, pending:, **)
          return unless pending&.dig(:delimited)
          return if turn[:withdrawal] || turn[:clarification] || turn[:reaction]

          unless turn[:signals].any? || turn[:preferences].any?
            return if Array(turn[:concepts]).empty?
            return unless profile.partnership.standing_facts.any? { |row| row[:evidence_ids].include?(token) }
          end

          turn.merge!(routing_only: false, observed_domain: turn[:domain])
          tracker = new(context: profile.context, agenda: profile.agenda)
          tracker.complete(turn: turn, token: token, pending: pending.merge(may_start: true))
          tracker.log.debug { "action=accept_reviewed_prose event_id=#{token} task=#{turn[:domain]}" }
          turn
        end

        def observe(turn:, conversation:, token:, awaiting_review: false, received_at: nil, **)
          inference = Legion::Settings[:extensions][:agentic][:inference]
          Legion::Extensions::Agentic::Inference.validate_settings!(config: inference, section: :forecast_evaluation)
          limits = inference[:forecast_evaluation]
          window = Legion::Settings[:gaia][:learning][:follow_up]
          # Judge both ends of the window by arrival, regardless of review latency.
          now = received_at.is_a?(Time) ? received_at.to_i : Time.now.to_i
          prior = consume_thread(conversation: conversation, now: now, limit: window[:max_threads])
          horizon = limits[:horizon_seconds]
          if turn[:delimited]
            return { prior: prior, conversation: conversation, at: now, horizon: horizon, delimited: true }
          end
          return if turn[:reaction] || turn[:preferences].any?

          # Until review decides whether this turn answers an open question,
          # a third turn must not grade it as a new task.
          awaiting = awaiting_review && turn[:signals].empty?
          hold = awaiting && !prior.nil?
          record(turn: turn, prior: prior, conversation: conversation, token: token, now: now,
                 horizon: horizon, window: window, may_start: !hold && !turn[:routing_only])
          return unless awaiting

          # Keep the original clock and prediction with this turn's job.
          { prior: prior, conversation: conversation, at: now, horizon: horizon,
            may_start: (hold || turn[:domain] == 'general') && !turn[:routing_only] }
        end

        def complete(turn:, token:, pending:, **)
          return unless pending

          # A provisional task opener can turn out to be a follow-up.
          @threads.reject! { |row| row[:forecast_id] == token } if turn[:signals].any? || turn[:preferences].any?
          return if turn[:preferences].any?

          inference = Legion::Settings[:extensions][:agentic][:inference]
          Legion::Extensions::Agentic::Inference.validate_settings!(config: inference, section: :forecast_evaluation)
          horizon = [pending[:horizon], inference[:forecast_evaluation][:horizon_seconds]].min
          record(turn: turn, token: token, prior: pending[:prior], conversation: pending[:conversation],
                 now: pending[:at], horizon: horizon, window: Legion::Settings[:gaia][:learning][:follow_up],
                 may_start: pending[:may_start])
        end

        def report(**)
          @episodes.map { |item| item[:task] }.uniq.map do |task|
            forecast(task).except(:evidence_ids, :candidate, :baseline).merge(task: task)
          end
        end

        def supports?(task:, focus:, **)
          forecast(task)[:focus] == focus
        end

        def forget!(task:, focus:, **)
          @episodes.reject! { |entry| entry[:task] == task && entry[:follow_up] == focus }
          @threads.reject! { |entry| entry[:task] == task }
          @episodes.each do |entry|
            next unless entry[:task] == task

            entry[:baseline] = nil if entry[:baseline] == focus
            next unless entry[:predicted] == focus || entry[:candidate] == focus

            # Preserve the person's unrelated question without retaining a
            # forecast or evidence references for a revoked topic.
            entry[:predicted] = nil
            entry[:candidate] = nil if entry.key?(:candidate)
            entry[:evidence_ids] = [] if entry.key?(:evidence_ids)
          end
        end

        private

        def consume_thread(conversation:, now:, limit:)
          @threads.reject! do |entry|
            horizon = entry.fetch(:horizon_seconds, Legion::Gaia::Mind::Store::LEGACY_FORECAST_SECONDS)
            now - entry[:at] > horizon
          end
          prior = @threads.last(limit).find { |entry| entry[:conversation] == conversation }
          @threads.reject! { |entry| entry[:conversation] == conversation }
          prior
        end

        # A smaller working window hides old evidence. Reserve one slot at a
        # time so a temporary policy change cannot truncate an existing list.
        def make_room(records, working:, retained:)
          capacity = [working, retained].max
          records.shift if records.size >= capacity
        end

        def start(conversation, task, now, token, horizon, window)
          return if @episodes.any? { |row| row[:conversation] == conversation && row[:task] == task }

          # Freeze both hypotheses before the next human question. Other threads
          # may finish in between or the process may restart before the answer.
          result = forecast(task)
          make_room(@threads, working: window[:max_threads],
                              retained: Legion::Settings[:gaia][:persistence][:follow_up_threads])
          @threads << { conversation: conversation, task: task, at: now, forecast_id: token, horizon_seconds: horizon,
                        predicted: result[:focus], candidate: result[:candidate],
                        evidence_ids: result[:evidence_ids], baseline: result[:baseline] }
        end

        def baseline(grades)
          counts = grades.map { |row| row[:follow_up] }.tally
          highest = counts.values.max
          counts.key(highest) if counts.values.count(highest) == 1
        end

        def record(turn:, prior:, conversation:, token:, now:, horizon:, window:, may_start:, **)
          if prior && (now - prior[:at]).between?(0, horizon) && qualifies?(prior, turn)
            append(prior, turn[:signals].first[:focus], token, now, window)
          elsif may_start && turn[:signals].empty? && turn[:domain] != 'general'
            start(conversation, turn[:domain], now, token, horizon, window)
          end
        end

        def qualifies?(prior, turn)
          signals = turn[:signals]
          return false if signals.empty?

          # Literal and reviewed readings can label the same question at
          # different levels of specificity. Count it only once.
          signals.all? do |signal|
            signal[:kind] == 'question' && !signal[:temporary] && signal[:focus] == signals.first[:focus] &&
              [prior[:task], 'general'].include?(signal[:domain])
          end
        end

        def append(anchor, actual, token, now, window)
          task = anchor[:task]
          make_room(@episodes, working: window[:max_episodes],
                               retained: Legion::Settings[:gaia][:persistence][:follow_up_episodes])
          # Preserve old pending conversations without inventing a baseline.
          frozen = if anchor[:forecast_id]
                     anchor.merge(observed_at: now)
                   else
                     anchor.slice(:conversation, :task, :predicted)
                   end
          @episodes << frozen.merge(follow_up: actual, id: token, source: 'human')
          result = forecast(task)
          return if result[:reason] == :insufficient_history

          retire_stale(task, result[:focus], token)
          return unless result[:focus]

          # Keep the real question IDs. A later forecast using one of the same
          # observations must not give it additional weight.
          signals = result[:evidence_ids].map do |id|
            { kind: 'question', id: "next.#{id}", source: 'human', domain: task,
              focus: result[:focus], at: Time.now.to_f }
          end
          @agenda.review(signals: signals)
        end

        def retire_stale(task, predicted, token)
          @agenda.review[:goals].each do |goal|
            next unless goal[:domain] == task && goal[:kind] == 'inquiry' && goal[:focus] != predicted
            next unless Legion::Gaia::Mind::Agenda::OPEN.include?(goal[:status])
            next unless goal[:evidence_ids].first.start_with?('next.')

            @agenda.conclude(goal_id: goal[:id], kind: 'disconfirmed', token: "miss.#{token}")
          end
        end

        def forecast_history(task)
          inference = Legion::Settings[:extensions][:agentic][:inference]
          Legion::Extensions::Agentic::Inference.validate_settings!(config: inference, section: :forecast_evaluation)
          limits = inference[:forecast_evaluation]
          learning = Legion::Settings[:extensions][:agentic][:learning][:forecast]
          count = [Legion::Settings[:gaia][:learning][:follow_up][:max_episodes],
                   limits[:max_episodes], learning[:max_episodes]].min
          # Keep the issuance policy in storage only. Inference accepts a
          # bounded batch of observations with its own fixed field list.
          rows = @episodes.select { |row| row[:task] == task }.last(count)
          [rows.map { |row| row.except(:horizon_seconds) }, count]
        end

        def forecast(task)
          episodes, history_limit = forecast_history(task)
          evaluation = Legion::Extensions::Agentic::Inference.evaluate_forecasts(task: task, episodes: episodes)
          grades = evaluation.fetch(:grades)
          # The predictor and comparator share the evaluator's independent
          # sample set. A rejected episode cannot contribute an extra vote.
          sequences = grades.map do |row|
            row.slice(:id, :conversation, :follow_up, :predicted).merge(task: task, source: 'human')
          end
          forecast = @forecaster.forecast_follow_up(task: task, episodes: sequences)
          result = forecast.slice(:status, :reason, :focus, :evidence_ids, :support, :opportunities)
          result = result.merge(candidate: result[:focus], baseline: baseline(grades),
                                evaluated: evaluation[:evaluated], correct: evaluation[:hits],
                                evaluation: evaluation.except(:grades).merge(baseline: :prior_mode))
          focus = result[:focus] || grades.reverse_each.find { |grade| grade[:candidate] }&.dig(:candidate)
          return result unless focus

          calibration = Legion::Extensions::MindGrowth::Runners::Analyzer.calibrate_forecast(
            focus: focus, grades: grades
          )
          if calibration[:success] && calibration[:mode] == :shadow && calibration[:recovery_hits] > history_limit
            calibration = calibration.merge(warning: :recovery_exceeds_history, history_limit: history_limit)
          end
          result[:calibration] = calibration
          return result unless result[:candidate] && calibration[:mode] == :shadow

          result.merge(status: :abstained, reason: :recalibrating, focus: nil)
        end
      end
    end
  end
end
