# frozen_string_literal: true

require 'spec_helper'
require 'sequel/extensions/migration'
require 'legion/extensions/agentic/affect/emotion/helpers/valence'
require 'legion/extensions/agentic/affect/emotion/runners/valence'

RSpec.describe Legion::Gaia::Mind::Observations do
  let(:db) { Sequel.sqlite }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: 'agent-a') }
  let(:mind) { Legion::Gaia::Mind.new(store: store) }
  let(:person) { 'principal-a' }
  let(:conversation) { 'conversation' }
  let(:affect) do
    valence = Legion::Extensions::Agentic::Affect::Emotion::Helpers::Valence.new_valence(urgency: 0.8)
    runner = Legion::Gaia::RunnerHost.new(
      runner_module: Legion::Extensions::Agentic::Affect::Emotion::Runners::Valence
    )
    arousal = runner.compute_arousal(valences: [valence]).fetch(:arousal)
    { status: :completed, meaningful: true, valence: valence, arousal: arousal }
  end

  before do
    Sequel::TimestampMigrator.new(db, Legion::Gaia::Mind::Store.migrations_path).run
  end

  after { db.disconnect }

  def accepted_turn(exchange:, runtime: mind, text: 'private_sample private_sample private_sample', **)
    result = runtime.observe(identity: person, conversation_id: conversation, exchange_id: exchange, content: text)
    expect(result).to include(recorded: true)
    ids = { identity: person, conversation_id: conversation, exchange_id: exchange }
    signal = ids.merge(source_type: :human_direct, received_at: Time.utc(2026, 1, 1, 6), value: text)
    ids.merge(signals: [signal])
  end

  def preview(turn:, runtime: mind, **)
    runtime.identity_check(identity: person, signals: turn[:signals], prior_results: measured_phases(turn: turn))
  end

  def finish(turn:, check:, runtime: mind, **)
    runtime.complete_tick(**turn, results: measured_phases(turn: turn).merge(identity_entropy_check: check))
  end

  def measured_phases(turn:, **)
    attention = { status: :completed, meaningful: true, filtered: turn[:signals] }
    { emotional_evaluation: affect, sensory_processing: attention }
  end

  def baseline(**)
    store.read(identity: person).dig(:self, :identity)
  end

  it 'commits each completed preview once against the prior baseline and restores the trend' do
    first = accepted_turn(exchange: 'first')
    check = preview(turn: first)
    expect(check).to include(status: :deferred, meaningful: false)
    expect(finish(turn: first, check: check)).to include(recorded: true, observation_count: 3)
    expect(baseline[:entropy_history]).to be_empty
    expect(baseline.dig(:model, :emotional_response, :mean)).to be_within(0.0001).of(affect[:arousal])

    second = accepted_turn(exchange: 'second')
    check = preview(turn: second)
    expect(check).to include(status: :completed, observation_count: 3)
    expect(preview(turn: second)).to eq(check)
    expect(baseline[:entropy_history]).to be_empty
    expect(finish(turn: second, check: check)).to include(recorded: true)
    expect(finish(turn: second, check: check)).to include(recorded: false, reason: :duplicate)
    expect(baseline[:entropy_history].map { |row| row[:entropy] }).to eq([check[:entropy]])

    restarted = Legion::Gaia::Mind.new(store: Legion::Gaia::Mind::Store.new(database: db, agent_id: 'agent-a'))
    third = accepted_turn(exchange: 'third', runtime: restarted, text: 'one two three')
    changed = preview(turn: third, runtime: restarted)
    expect(changed).to include(trend: :rising, observation_count: 6)
    expect(finish(turn: third, check: changed, runtime: restarted)).to include(recorded: true)
    expect(baseline[:entropy_history].last[:entropy]).to eq(changed[:entropy])
    expect(db[:gaia_minds].get(:snapshot)).not_to include('private_sample')
  end

  it 'ignores missing, invalid, failed and unattended affect without manufacturing entropy history' do
    invalid = [nil, affect.merge(status: :failed), affect.merge(meaningful: false), affect.merge(arousal: 1.1),
               affect.merge(arousal: Float::NAN), affect.merge(arousal: Float::INFINITY),
               affect.except(:arousal).merge(valence: { valence: 1.0 })]
    invalid.each_with_index do |phase, index|
      turn = accepted_turn(exchange: "missing-#{index}")
      result = mind.complete_tick(**turn, results: { emotional_evaluation: phase })
      expect(result).to include(recorded: true)
    end
    turn = accepted_turn(exchange: 'unattended')
    phases = { emotional_evaluation: affect,
               sensory_processing: { status: :completed, meaningful: true, filtered: [] },
               identity_entropy_check: { status: :skipped, meaningful: false, entropy: 0.5 } }
    mind.complete_tick(**turn, results: phases)
    expect(baseline.dig(:model, :emotional_response, :observations)).to eq(0)
    expect(baseline.dig(:model, :temporal_patterns, :observations)).to eq(invalid.size + 1)
    expect(baseline[:entropy_history]).to be_empty
  end

  it 'declines idle, unaccepted and mismatched inputs and refuses to update while quiescing' do
    turn = accepted_turn(exchange: 'first')
    signal = turn[:signals].first
    invalid = [[], [signal.merge(source_type: :ambient)], [signal.merge(identity: 'other')],
               [signal.merge(principal_id: 'other')], [signal.merge(exchange_id: 'unseen')],
               [signal.merge(conversation_id: 'elsewhere')], [signal, signal.merge(identity: 'other')]]
    invalid.each do |signals|
      expect(preview(turn: turn.merge(signals: signals))).to include(status: :skipped, meaningful: false)
      expect(mind.complete_tick(**turn, signals: signals, results: {})).to be_nil
    end
    stopping = { post_tick_reflection: { status: :skipped, reason: :gaia_shutting_down } }
    expect(mind.complete_tick(**turn, results: stopping)).to be_nil
    expect(store.read(identity: person)).not_to have_key(:self)
    expect(finish(turn: turn, check: preview(turn: turn))).to include(recorded: true)
  end
end
