# frozen_string_literal: true

require 'spec_helper'
require 'sequel/extensions/migration'
require 'legion/gaia/mind'

RSpec.describe Legion::Gaia::Mind::FollowUp do
  include_context 'a migrated GAIA database'

  let(:owner) { 'partner-a' }
  let(:task) { 'release_review' }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: 'instance-a') }

  def brain(**)
    Legion::Gaia::Mind.new(store: store)
  end

  def anchor(index:, **)
    brain.observe(identity: owner, conversation_id: "thread-#{index}", exchange_id: 'open', content: 'Can we ship?')
  end

  def answer(index:, focus:, **)
    brain.observe(identity: owner, conversation_id: "thread-#{index}", exchange_id: 'reply',
                  content: "What about the #{focus}?")
  end

  def pair(index:, focus:, **)
    expect(anchor(index: index)).to include(recorded: true)
    expect(answer(index: index, focus: focus)).to include(recorded: true)
  end

  def report(**)
    brain.report(identity: owner).fetch(:anticipations).first
  end

  def with_forecast(**policy, &)
    Legion::Settings.with_overlay(extensions: { agentic: { inference: { forecast_evaluation: policy } } }, &)
  end

  def with_learning(**policy, &)
    Legion::Settings.with_overlay(extensions: { agentic: { learning: { forecast: policy } } }, &)
  end

  it 'withholds an unsupported inquiry and its preparation on restart while keeping the original evidence' do
    3.times { |index| pair(index: index, focus: 'sources') }
    expect(brain.prepare_next).to eq(status: :prepared)
    original = brain.report(identity: owner)
    goal = original.fetch(:selected_goal)
    expect(goal).to include(focus: 'sources')
    expect(original[:preparations].first).to include(goal_id: goal[:id])

    with_learning(min_support: 5) do
      expect(report).to include(status: :abstained, reason: :insufficient_history)
      current = brain.report(identity: owner)
      expect(current).to include(selected_goal: nil, preparations: [])
      expect(current[:goals]).to include(hash_including(id: goal[:id], status: 'blocked'))
      expect(brain.decide(identity: owner, task: task)).to include(status: :abstained)
    end
    with_forecast(max_episodes: 1) do
      active = brain
      result = active.observe(identity: owner, conversation_id: 'later', exchange_id: 'open', content: 'Can we ship?')
      expect(result[:recorded]).to be(true)
      expect(active.guidance(identity: owner, conversation_id: 'later', exchange_id: 'open')).to be_empty
      expect(active.observe(identity: owner, conversation_id: 'later', exchange_id: 'reply',
                            content: 'What about the sources?')).to include(recorded: true)
      expect(report.dig(:evaluation, :samples)).to eq(1)
    end

    restored = brain.report(identity: owner)
    expect(restored[:selected_goal]).to eq(goal)
    expect(restored[:preparations]).to eq(original[:preparations])
    expect(restored.dig(:anticipations, 0, :evaluation, :samples)).to eq(4)
  end

  it 'keeps the opening prediction frozen while applying both callers’ limits to the next forecast' do
    with_learning(min_support: 2, max_episodes: 2) do
      2.times { |index| pair(index: index, focus: 'sources') }
      expect(report).to include(status: :predicted, support: 2)
      anchor(index: 'late')
    end
    with_learning(min_support: 5) do
      expect(answer(index: 'late', focus: 'sources')).to include(recorded: true)
      expect(report).to include(status: :abstained, evaluated: 1, correct: 1)
      expect(brain.prepare_next).to eq(status: :deferred)
      expect(brain.report(identity: owner)).to include(selected_goal: nil, preparations: [])
    end
    with_learning(min_support: 2, max_episodes: 2) do
      expect(report).to include(status: :predicted, support: 2, evaluation: hash_including(samples: 2))
      with_forecast(max_episodes: 1) do
        expect(report).to include(status: :abstained, support: 1, evaluation: hash_including(samples: 1))
      end
    end
    expect(brain.decide(identity: owner, task: task)).to include(status: :chosen, focus: 'sources')
  end

  it 'counts support above the receipt size and keeps the bounded proof on a later opening' do
    with_learning(min_support: 5) do
      5.times { |index| pair(index: index, focus: 'sources') }
      expect(report).to include(status: :predicted, support: 5)
      expect(anchor(index: 5)).to include(recorded: true)
      pending = store.read(identity: owner)[:contexts].first.fetch(:threads).last
      expect(pending[:evidence_ids].uniq.size).to eq(4)
      expect(answer(index: 5, focus: 'sources')).to include(recorded: true)
      expect(report).to include(support: 6, evaluated: 1, correct: 1)
    end
  end

  it 'lets a larger window use more of the stored history and retain it across a narrower restart' do
    pair(index: 0, focus: 'sources')
    store.update(identity: owner) do |state, _token|
      episodes = state.fetch(:contexts).first.fetch(:episodes)
      template = episodes.first
      95.times do |index|
        episodes << template.merge(id: Digest::SHA256.hexdigest("pair-#{index}"),
                                   conversation: Digest::SHA256.hexdigest("thread-#{index}"),
                                   forecast_id: Digest::SHA256.hexdigest("forecast-#{index}"))
      end
      { recorded: true }
    end

    expanded = { gaia: { learning: { follow_up: { max_episodes: 97 } } } }
    Legion::Settings.with_overlay(expanded) do
      pair(index: 'extra', focus: 'sources')
      expect(report.dig(:evaluation, :samples)).to eq(97)
    end
    expect(report.dig(:evaluation, :samples)).to eq(96)
    pair(index: 'later', focus: 'sources')
    Legion::Settings.with_overlay(expanded) { expect(report.dig(:evaluation, :samples)).to eq(97) }
  end

  it 'matches the oldest of 33 independent pending threads when the configured window includes it' do
    Legion::Settings.with_overlay(gaia: { learning: { follow_up: { max_threads: 33 } } }) do
      33.times { |index| anchor(index: index) }
      expect(store.read(identity: owner)[:contexts].first[:threads].size).to eq(33)
      answer(index: 0, focus: 'sources')
      expect(report.dig(:evaluation, :samples)).to eq(1)
    end
  end

  it 'sends a recent bounded sample to Inference and preserves the full history for a policy rollback' do
    5.times { |index| pair(index: index, focus: 'sources') }
    with_forecast(max_episodes: 3) do
      expect(report).to include(status: :predicted, support: 3, evaluation: hash_including(samples: 3))
      Legion::Settings.with_overlay(gaia: { learning: { follow_up: { max_episodes: 1 } } }) do
        expect(report).to include(status: :abstained, support: 1, evaluation: hash_including(samples: 1))
        pair(index: 5, focus: 'risks')
        expect(report.dig(:evaluation, :samples)).to eq(1)
      end
      expect(report.dig(:evaluation, :samples)).to eq(3)
    end
    expect(report.dig(:evaluation, :samples)).to eq(6)
  end

  it 'retains the configured reserve beyond a small working window and allows an explicit zero reserve' do
    policy = { learning: { follow_up: { max_threads: 1, max_episodes: 1 } },
               persistence: { follow_up_threads: 0, follow_up_episodes: 2 } }
    Legion::Settings.with_overlay(gaia: policy) do
      3.times { |index| pair(index: index, focus: 'sources') }
      anchor(index: 'pending-a')
      anchor(index: 'pending-b')
      snapshot = store.read(identity: owner).fetch(:contexts).first
      expect(snapshot[:threads].size).to eq(1)
      expect(snapshot[:episodes].size).to eq(2)
      expect(report.dig(:evaluation, :samples)).to eq(1)
    end
    expect(report.dig(:evaluation, :samples)).to eq(2)
  end

  it 'retains pending threads when the working set shrinks, but never grades a reply excluded by that policy' do
    3.times { |index| anchor(index: index) }
    Legion::Settings.with_overlay(gaia: { learning: { follow_up: { max_threads: 1 } } }) do
      answer(index: 0, focus: 'risks')
      expect(report).to be_nil
      answer(index: 2, focus: 'sources')
    end
    answer(index: 1, focus: 'sources')
    expect(report).to include(support: 2, evaluation: hash_including(samples: 2))
  end

  it 'keeps the original eligibility deadline across reloads and honors a narrower live deadline' do
    opened = Time.utc(2026, 5, 1)
    allow(Time).to receive(:now).and_return(opened)
    with_forecast(horizon_seconds: 10) { anchor(index: 0) }
    with_forecast(horizon_seconds: 60) { anchor(index: 1) }
    allow(Time).to receive(:now).and_return(opened + 11)
    with_forecast(horizon_seconds: 120) { answer(index: 0, focus: 'sources') }
    with_forecast(horizon_seconds: 10) { answer(index: 1, focus: 'sources') }
    expect(report).to be_nil
  end

  it 'restores long-horizon grades under a shorter policy and makes them eligible again without rewriting' do
    opened = Time.utc(2026, 5, 1)
    allow(Time).to receive(:now).and_return(opened)
    with_forecast(horizon_seconds: 7200) do
      anchor(index: 0)
      allow(Time).to receive(:now).and_return(opened + 7200)
      expect(answer(index: 0, focus: 'sources')).to include(recorded: true)
      expect(report.dig(:evaluation, :samples)).to eq(1)
    end
    expect(report.dig(:evaluation, :samples)).to eq(0)
    pair(index: 1, focus: 'risks')
    with_forecast(horizon_seconds: 7200) { expect(report.dig(:evaluation, :samples)).to eq(2) }
  end

  it 'keeps the original one-hour limit for a legacy pending forecast without an issuance window' do
    opened = Time.utc(2026, 5, 1)
    allow(Time).to receive(:now).and_return(opened)
    anchor(index: 0)
    store.update(identity: owner) do |state, _token|
      state.fetch(:contexts).first.fetch(:threads).first.delete(:horizon_seconds)
      { recorded: true }
    end
    allow(Time).to receive(:now).and_return(opened + 3601)
    with_forecast(horizon_seconds: 7200) do
      answer(index: 0, focus: 'sources')
      expect(report).to be_nil
    end
  end

  it 'keeps runner metadata and evidence identifiers out of both abstentions and predictions' do
    pair(index: 0, focus: 'sources')
    expect(report).to include(status: :abstained, support: 1)
    expect(report.keys).not_to include(:success, :candidate, :evidence_ids, :baseline)
    2.times { |index| pair(index: index + 1, focus: 'sources') }
    expect(report).to include(status: :predicted, focus: 'sources', support: 3)
    expect(report.keys).not_to include(:success, :candidate, :evidence_ids, :baseline)
  end

  it 'freezes the forecast when a thread opens, even if another thread finishes first' do
    3.times { |index| pair(index: index, focus: 'sources') }
    anchor(index: 'held')
    anchor(index: 'silent')
    3.times { |index| pair(index: index + 3, focus: 'risks') }
    expect(report[:focus]).to eq('risks')
    expect(answer(index: 'held', focus: 'sources')).to include(recorded: true)
    expect(answer(index: 'held', focus: 'risks')).to include(recorded: false, reason: :duplicate)

    expect(report[:evaluation]).to include(samples: 7, abstained: 5, evaluated: 2, hits: 1, misses: 1,
                                           paired: 2, baseline_hits: 1, coverage: 2.fdiv(7))
    expect(report[:evaluation]).not_to have_key(:grades)
    expect(report.to_s).not_to include('thread-', 'forecast_id', 'evidence_ids')
    expect(store.read(identity: 'partner-b')).to be_nil
    expect(brain.report(identity: owner, project: 'another')[:anticipations]).to be_empty
  end

  it 'compares the forecast to a prior frequency baseline only where both predicted' do
    6.times { |index| pair(index: index, focus: 'sources') }
    4.times { |index| pair(index: index + 6, focus: 'risks') }
    expect(report[:evaluation]).to include(paired: 5, hits: 4, wins: 1, losses: 0, baseline_hits: 3)
    pair(index: 10, focus: 'sources')
    expect(report[:evaluation]).to include(paired: 6, wins: 1, losses: 1, lift: 0.0)
  end

  it 'withholds an overconfident inquiry until two new predictions match independently observed questions' do
    %w[sources sources sources risks sources sources risks sources sources].each_with_index do |focus, index|
      pair(index: index, focus: focus)
    end
    expect(report).to include(status: :abstained, reason: :recalibrating, focus: nil)
    expect(report[:calibration]).to include(focus: 'sources', mode: :shadow, hits_needed: 2)
    expect(brain.decide(identity: owner, task: task)).to include(status: :abstained)
    pair(index: 9, focus: 'sources')
    expect(report[:calibration]).to include(mode: :shadow, hits_needed: 1)
    expect(brain.report(identity: owner)[:selected_goal]).to be_nil
    pair(index: 10, focus: 'sources')
    expect(report[:calibration]).to include(mode: :eligible, reason: :requalified, withheld: 2)
    expect(report[:evaluation]).to include(samples: 11, evaluated: 2, hits: 0, misses: 2)
    expect(brain.decide(identity: owner, task: task)).to include(status: :chosen, focus: 'sources')
    pair(index: 11, focus: 'sources')
    expect(report[:evaluation]).to include(samples: 12, evaluated: 3, hits: 1, misses: 2)
  end

  it 'retains an unrelated question but drops any references to a forgotten forecast' do
    3.times { |index| pair(index: index, focus: 'sources') }
    pair(index: 3, focus: 'risks')
    anchor(index: 'pending')
    context = store.read(identity: owner)[:contexts].first
    learner = Legion::Gaia::Mind::FollowUp.new(context: context, agenda: nil)
    learner.forget!(task: task, focus: 'sources')
    expect(context[:episodes]).to contain_exactly(hash_including(follow_up: 'risks', predicted: nil,
                                                                 baseline: nil, candidate: nil, evidence_ids: []))
    expect(context[:threads]).to be_empty
    expect(learner.report.first[:evaluation]).to include(samples: 1, evaluated: 0)
  end

  it 'keeps a healthy short history eligible when the recovery threshold exceeds capacity' do
    policy = { extensions: { mind_growth: { forecast_calibration: { recovery_hits: 7 } } } }
    Legion::Settings.with_overlay(policy) do
      3.times { |index| pair(index: index, focus: 'sources') }
      before = store.read(identity: owner)
      with_forecast(max_episodes: 6) do
        expect(report).to include(status: :predicted, focus: 'sources',
                                  calibration: hash_including(success: true, mode: :eligible))
        expect(report[:calibration]).not_to have_key(:warning)
        expect(brain.decide(identity: owner, task: task)).to include(status: :chosen, focus: 'sources')
      end
      expect(store.read(identity: owner)).to eq(before)
    end
  end

  it 'identifies an unreachable recovery streak without using the history reserve or changing the pause' do
    policy = { extensions: { mind_growth: { forecast_calibration: { recovery_hits: 7 } } } }
    Legion::Settings.with_overlay(policy) do
      history = %w[sources sources sources risks sources sources risks sources sources] + (['sources'] * 6)
      history.each_with_index { |focus, index| pair(index: index, focus: focus) }
      before = store.read(identity: owner)
      warning = { mode: :shadow, recovery_hits: 7, hits_needed: 1, history_limit: 6,
                  warning: :recovery_exceeds_history }
      with_learning(max_episodes: 6) { expect(report[:calibration]).to include(warning) }
      with_forecast(max_episodes: 6) { expect(report[:calibration]).to include(warning) }
      Legion::Settings.with_overlay(gaia: { learning: { follow_up: { max_episodes: 6 } } }) do
        expect(report).to include(reason: :recalibrating, calibration: hash_including(warning))
        expect(brain.decide(identity: owner, task: task)).to include(status: :abstained)
      end
      with_forecast(max_episodes: 7) { expect(report[:calibration]).not_to have_key(:warning) }
      expect(report[:calibration]).not_to have_key(:warning)
      expect(store.read(identity: owner)).to eq(before)
    end
  end

  it 'uses the same validated opportunities for training and evaluation without reconstructing older forecasts' do
    3.times { |index| pair(index: index, focus: 'sources') }
    context = store.read(identity: owner)[:contexts].first
    episodes = context[:episodes]
    episodes[0] = episodes[0].slice(:conversation, :task, :predicted, :id, :follow_up, :source)
    episodes.last[:evidence_ids] = [episodes.last[:id]]
    result = Legion::Gaia::Mind::FollowUp.new(context: context, agenda: nil).report.first
    expect(result).to include(opportunities: 2, support: 2, status: :abstained)
    expect(result[:evaluation]).to include(samples: 2, evaluated: 0, paired: 0, baseline_accuracy: nil)
  end
end
