# frozen_string_literal: true

require 'spec_helper'
require 'sequel/extensions/migration'
require 'legion/gaia/mind'

RSpec.describe Legion::Gaia::Mind::FollowUp do
  let(:db) { Sequel.sqlite }
  let(:owner) { 'partner-a' }
  let(:task) { 'release_review' }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: 'instance-a') }

  before { Sequel::TimestampMigrator.new(db, Legion::Gaia::Mind::Store.migrations_path).run }
  after { db.disconnect }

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
