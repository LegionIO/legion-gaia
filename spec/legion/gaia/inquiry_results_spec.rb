# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind::InquiryResults do
  include_context 'a verified GAIA partnership'

  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:question) { 'Could the latch depend on pressure rather than elapsed time?' }
  let(:seed) { 'Investigate the observed reset.' }
  let(:completed) do
    { success: true, status: :completed, fleet: false, run_id: 'native-run', session_id: 'native-run', turns: 2,
      transcript: [{ producer: :first, index: 0, content: 'The reset is observable.', usage: {} },
                   { producer: :second, index: 1, content: "One distinction remains. #{question}", usage: {} }],
      dispatches: [{ turn: 1, seat: :first, request_id: 'request-first' },
                   { turn: 2, seat: :second, request_id: 'request-second' }], usage: {} }
  end

  before do
    expect(Legion::Gaia.observe_turn(identity: person, conversation_id: 'opening', exchange_id: 'opening',
                                     content: 'An opening contact.')).to include(observed: true)
  end

  def intake(active: Legion::Gaia.mind, **changes)
    state = store.read(identity: person)
    active.retain_inquiry_result(
      identity: person, context_key: 'global', generation: state[:generation], result: completed, question: question,
      turn: 2, seed: seed, seed_origins: [], **changes
    )
  end

  it 'retains the exact participant occurrence on the existing scoped receiver once without a human observation' do
    state = store.read(identity: person)
    original_observations = state[:observations]
    runner = Legion::Gaia.registry.curiosity_for(identity: person, context_key: 'global',
                                                 generation: state[:generation])
    expect(runner).to be_a(Legion::Gaia::RunnerHost)
    expect(runner).to receive(:generate_wonder).once.and_call_original
    expect(Legion::LLM).not_to receive(:chat)
    expect(Legion::LLM).not_to receive(:structured)
    expect(seed).not_to include('pressure')
    first = intake
    expect(first).to include(recorded: true, retained: true)
    expect(intake).to include(recorded: false, retained: true, source: first[:source])
    expect(store.read(identity: person)[:observations]).to eq(original_observations)
    row = store.read(identity: person)[:contexts].first[:retained_questions].first
    expect(row[:source]).to eq(first[:source])
    expect(row[:question]).to eq(question)
    expect(row[:inquiry]).to eq(run_id: 'native-run', turn: 2, request_id: 'request-second',
                                question_digest: Digest::SHA256.hexdigest(question),
                                seed_digest: Digest::SHA256.hexdigest(seed), seed_origins: [])
    stored = Legion::Data::Model::Local::Gaia::Mind.on(database: db).get(:snapshot)
    expect(stored).not_to include(seed, 'The reset is observable.')
    restart
    current = report[:questions].find { |item| item[:source] == first[:source] }
    expect(current).to include(question: question, support: :unknown, consequence: :unknown, inquiry: row[:inquiry])
    expect(store.read(identity: person)[:observations]).to eq(original_observations)
  end

  it 'refuses incomplete, mismatched, absent and changed occurrences without allocating a wonder' do
    before = store.read(identity: person)
    changed = completed.merge(dispatches: completed[:dispatches].map { |row| row.merge(turn: 1) })
    [completed.merge(success: false), completed.merge(status: :error), completed.merge(continue: true),
     changed].each do |result|
      expect(intake(result:)).to include(recorded: false, retained: false, reason: :invalid_inquiry_result)
    end
    expect(intake(question: 'A question absent from the actual turn?')).to include(recorded: false, retained: false)
    expect(intake(turn: 1)).to include(recorded: false, retained: false)
    expect(store.read(identity: person)).to eq(before)
  end

  it 'keeps owner and generation separate and does not retain a stale or withdrawn source' do
    state = store.read(identity: person)
    expect(intake(generation: 'f' * 64)).to include(recorded: false, retained: false)
    expect(intake(context_key: 'a' * 64)).to include(recorded: false, retained: false)
    expect(intake(source_trace_ids: ['missing-trace'])).to include(recorded: false, retained: false)
    expect(store.read(identity: person)).to eq(state)
    active = Legion::Gaia.mind
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
      expect(intake(active:)).to include(recorded: false, retained: false)
    end
    expect(store.read(identity: person)).to eq(state)
  end

  it 'does not lend one completed occurrence a different seed or origin after retention' do
    first = intake
    expect(first).to include(retained: true)
    before = store.read(identity: person)
    expect(intake(seed: 'A different admitted input.')).to include(recorded: false, reason: :inquiry_source_conflict)
    expect(intake(seed_origins: [%w[human_direct another another]]))
      .to include(recorded: false, reason: :inquiry_source_conflict)
    expect(store.read(identity: person)).to eq(before)
  end

  it 'rejects a changed owner context at the atomic write before allocating a wonder' do
    active = Legion::Gaia::Mind.new(store:, registry: Legion::Gaia.registry)
    original = store.read(identity: person)
    runner = Legion::Gaia.registry.curiosity_for(identity: person, context_key: 'global',
                                                 generation: original[:generation])
    expect(runner).not_to receive(:generate_wonder)
    allow(store).to receive(:update).and_wrap_original do |writer, **arguments, &mutation|
      writer.call(identity: person) do |state|
        state[:contexts].first[:pending] = true
        { recorded: true }
      end
      writer.call(**arguments, &mutation)
    end
    expect(intake(active:)).to include(recorded: false, retained: false, reason: :stale_inquiry)
    current = store.read(identity: person)
    expect(current[:contexts].first[:pending]).to be(true)
    expect(current[:contexts].first).not_to have_key(:retained_questions)
    expect(current[:observations]).to eq(original[:observations])
  end
end
