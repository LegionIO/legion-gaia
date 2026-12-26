# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind::PendingTick do
  include_context 'a verified GAIA partnership'

  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }

  def deliver(index:, owner: person, project: nil, text: 'Check the delivery date.')
    Legion::Gaia.observe_turn(identity: owner, content: text, project: project, conversation_id: 'thread',
                              exchange_id: "turn-#{index}")
  end

  def owner_state(owner: person)
    store.read(identity: owner)
  end

  def samples(owner: person)
    owner_state(owner: owner).fetch(:pending_ticks)
  end

  def fingerprint(owner: person)
    owner_state(owner: owner).dig(:self, :identity, :model)
  end

  def accepted_preference(project:)
    claim = { kind: 'preference', action: 'assert', scope: 'project', topic: 'release format',
              value: 'side by side', cues: ['checklist'], source: 'explicit', confidence: 1.0 }
    store.update(identity: person) do |state, _token|
      profile = Legion::Gaia::Mind::Experience.new(store: store, state: state, project: project)
      partner = profile.partnership
      receipt = state[:pending_ticks].find { |row| row[:context_key] == profile.context[:key] }
      partner.learn(turn: { concepts: [claim] }, conversation: partner.thread(conversation_id: 'thread'),
                    token: receipt.fetch(:event), imprint: Legion::Gaia::Mind::Experience.imprint_for(state:))
      { recorded: true, concept: partner.report[:concepts].first.fetch(:id) }
    end.fetch(:concept)
  end

  it 'retains the measured order across a burst, an evicted signal, retry and restart' do
    texts = ['red red red red', 'orange red', 'blue blue red red', 'blue red pink']
    texts.each_with_index do |text, index|
      expect(deliver(index: index, owner: 'control', text: text)).to include(observed: true)
      Legion::Gaia.heartbeat
    end
    reference = fingerprint(owner: 'control')[:vocabulary_patterns]
    Legion::Settings.with_overlay(gaia: { tick: { signal_capacity: 1 } }) do
      texts.each_with_index do |text, index|
        expect(deliver(index: index, text: text, project: "project-#{index % 2}")).to include(observed: true)
      end
      expect(samples.map { |row| row[:context_key] }.uniq.size).to eq(2)
      expect(Legion::JSON.dump(samples)).not_to include('red', 'blue', 'project-', 'thread', 'turn-', person)
      expect(Legion::Gaia.heartbeat).to include(exchange_id: 'turn-3')
      expect(samples.size).to eq(3)
      restart
      expect(deliver(index: 3, text: texts.last, project: 'project-1')).to include(reason: :duplicate)
      12.times { Legion::Gaia.heartbeat }
      expect(samples).to be_empty
      expect(fingerprint[:vocabulary_patterns]).to include(reference.slice(:mean, :variance, :observations))
      expect(fingerprint[:temporal_patterns][:observations]).to eq(4)
      expect(owner_state[:observations]).to eq(4)
      restart
      4.times { Legion::Gaia.heartbeat }
      expect(fingerprint[:vocabulary_patterns][:observations]).to eq(4)
    end
  end

  it 'applies oldest evidence at the configured bound without duplicating still buffered live turns' do
    Legion::Settings.with_overlay(gaia: { learning: { context: { pending_measurements: 1 } } }) do
      4.times do |index|
        expect(deliver(index: index)).to include(observed: true)
        expect(samples.size).to eq(1)
      end
      expect(fingerprint[:vocabulary_patterns][:observations]).to eq(3)
      4.times do |index|
        tick = Legion::Gaia.heartbeat
        expect(tick).to include(exchange_id: "turn-#{index}")
        expect(tick.dig(:individuality, :recorded)).to be(true)
      end
      expect(samples).to be_empty
      expect(fingerprint[:vocabulary_patterns][:observations]).to eq(4)
      expect(fingerprint[:temporal_patterns][:observations]).to eq(4)
    end
  end

  it 'retains a drained observation after an interrupted commit without manufacturing affect or idle clocks' do
    expect(deliver(index: 1)).to include(observed: true)
    allow(Legion::Gaia.mind).to receive(:complete_tick).and_raise(IOError, 'interrupted write')
    Legion::Gaia.heartbeat
    expect(samples.size).to eq(1)
    restart
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
      Legion::Gaia.heartbeat
      expect(samples.size).to eq(1)
    end
    3.times { Legion::Gaia.heartbeat }
    expect(samples).to be_empty
    expect(fingerprint[:emotional_response][:observations]).to eq(0)
    expect(fingerprint[:temporal_patterns][:observations]).to eq(1)
    expect(owner_state).not_to have_key(:idle_schedule)
  end

  it 'keeps the latest admitted context when an older buffered turn finishes and ignores retries' do
    now = Time.now.utc
    allow(Time).to receive(:now) { now }
    expect(deliver(index: 1, project: 'blue')).to include(observed: true, learned: false)
    expect(owner_state).not_to have_key(:idle_schedule)
    expect(deliver(index: 2, project: 'blue',
                   text: 'For releases, always check rollback first.')).to include(learned: true)
    pending = owner_state.fetch(:idle_schedule)
    expect(pending[:context_key]).to eq(store.digest(parts: %w[project blue]))
    expect(pending[:clock]).to include(mode: 'full_active', last_dream_completed_at: nil, last_dream_deferred_at: nil)
    now += 1
    expect(deliver(index: 2, project: 'blue',
                   text: 'For releases, always check rollback first.')).to include(reason: :duplicate)
    expect(Legion::Gaia.heartbeat).to include(exchange_id: 'turn-1')
    expect(owner_state[:idle_schedule]).to eq(pending)
    expect(Legion::Gaia.heartbeat).to include(exchange_id: 'turn-2')
    expect(owner_state.dig(:idle_schedule, :clock, :last_signal_at)).to be > pending.dig(:clock, :last_signal_at)
  end

  it 'binds grouped signals to the unique accepted message and excludes group arousal' do
    expect(deliver(index: 1, text: 'one two three', project: 'current')).to include(observed: true)
    correlation = { identity: person, conversation_id: 'thread', exchange_id: 'turn-1' }
    accepted = correlation.merge(source_type: :human_direct, context_key: samples.first[:context_key],
                                 value: 'changed changed changed')
    auxiliary = correlation.merge(source_type: :ambient, signal_only: true, value: 'tool result')
    results = { emotional_evaluation: { status: :completed, meaningful: true, arousal: 1.0 } }
    measure = lambda do |signals|
      Legion::Gaia.mind.complete_tick(**correlation, results: results, signals: signals)
    end
    expect(measure.call([accepted, auxiliary.merge(context_key: 'elsewhere')])).to be_nil
    expect(measure.call([accepted, accepted])).to be_nil
    expect(measure.call([accepted, auxiliary])).to include(recorded: true)
    expect(measure.call([accepted, auxiliary])).to include(recorded: false, reason: :duplicate)
    expect(fingerprint[:vocabulary_patterns]).to include(observations: 1, mean: 1.0)
    expect(fingerprint[:emotional_response][:observations]).to eq(0)
    expect(samples).to be_empty
  end

  it 'rejects extra fields, impossible dimensions, duplicate events and mismatched generations' do
    expect(deliver(index: 1)).to include(observed: true)
    current = owner_state
    sample = samples.first
    expect(described_class.valid?(state: current)).to be(true)
    expect(described_class.valid?(state: current.except(:pending_ticks))).to be(true)
    expect(described_class.valid?(state: current.merge(pending_ticks: [sample, sample]))).to be(false)
    [{ message: 'content' }, { event: 'wrong' }, { context_key: 'wrong' }, { generation: 'a' * 64 },
     { stage: 'claimed' }, { revision: 2 }, { received_at: nil },
     { measurements: { emotional_response: 0.9 } }, { measurements: { vocabulary_patterns: 5.0 } }].each do |edit|
      tampered = current.merge(pending_ticks: [sample.merge(edit)])
      expect(described_class.valid?(state: tampered)).to be(false)
    end
  end

  it 'checks for an interrupted admission from another writer on retry, using the original sample once' do
    Legion::Gaia.heartbeat
    expect(Legion::Gaia.mind.measurement_scan_due?).to be(false)
    transaction = Legion::Gaia::Mind.new(store: store)
    original = transaction.observe(identity: person, content: 'same same', received_at: Time.utc(2026, 1, 1, 6),
                                   conversation_id: 'thread', exchange_id: 'turn-1')
    expect(original).to include(recorded: true)
    expect(samples.first).to include(stage: 'sampled', revision: 1,
                                     measurements: { vocabulary_patterns: 0.5, temporal_patterns: 0.25 })
    expect(deliver(index: 1)).to include(observed: false, reason: :duplicate)
    3.times { Legion::Gaia.heartbeat }
    expect(samples).to be_empty
    expect(fingerprint[:vocabulary_patterns]).to include(mean: 0.5, observations: 1)
    expect(fingerprint[:temporal_patterns]).to include(mean: 0.25, observations: 1)
    expect(owner_state[:observations]).to eq(1)
    expect(Legion::Gaia.mind.measurement_scan_due?).to be(false)
  end

  it 'retires pending measurements and raw signals only for the withdrawn owner and project' do
    expect(deliver(index: 1, project: 'archive')).to include(observed: true)
    expect(deliver(index: 2, project: 'current')).to include(observed: true)
    expect(deliver(index: 1, project: 'archive', owner: 'other')).to include(observed: true)
    id = accepted_preference(project: 'archive')
    feedback = { identity: person, project: 'archive', concept_id: id, evidence_id: 'delete', outcome: 'forgotten' }
    expect(Legion::Gaia.record_concept_feedback(**feedback)).to include(reason: :confirmation_required)
    expect(samples.size).to eq(2)
    changed = Legion::Gaia.record_concept_feedback(**feedback, confirm: true)
    expect(changed).to include(recorded: true, reason: :forgotten)
    expect(changed).not_to have_key(:context_key)
    expect(samples.map { |row| row[:context_key] }).to eq([store.digest(parts: %w[project current])])
    expect(samples(owner: 'other').size).to eq(1)
    expect(Legion::Gaia.partner_observations.size).to eq(2)
    expect(Legion::Gaia.heartbeat).to include(identity: person, exchange_id: 'turn-2')
    expect(Legion::Gaia.heartbeat).to include(identity: 'other', exchange_id: 'turn-1')
    expect(samples).to be_empty
    expect(samples(owner: 'other')).to be_empty
    expect(fingerprint[:vocabulary_patterns][:observations]).to eq(1)
  end

  it 'does not recover measurements for blocked or erased people or for another instance' do
    [person, 'gone', 'denied'].each { |owner| expect(deliver(index: 1, owner: owner)).to include(observed: true) }
    restart(id: 'other-agent')
    4.times { Legion::Gaia.heartbeat }
    expect(samples.size).to eq(1)
    restart
    expect(Legion::Gaia.erase_private_mind!(identity: 'gone')).to include(erased: true)
    Legion::Gaia::BondRegistry.record_bond_state!(identity: 'denied', state: :revoked)
    6.times { Legion::Gaia.heartbeat }
    expect(samples).to be_empty
    expect(owner_state(owner: 'gone')).to be_nil
    expect(samples(owner: 'denied').size).to eq(1)
    expect(fingerprint(owner: 'denied')).to be_nil
  end

  it 'binds recovery to the active instance and its own grants, independent of a call-site block' do
    expect(deliver(index: 1)).to include(observed: true)
    previous = Legion::Gaia.mind
    previous.recover_measurement { raise 'unexpected owner callback' }
    expect(samples.size).to eq(1)
    restart
    previous.recover_measurement { raise 'stale owner callback' }
    active = Legion::Gaia.mind
    allow(Legion::Gaia).to receive(:private_capability?).and_call_original
    allow(Legion::Gaia).to receive(:private_capability?).with(capability: :read).and_return(false)
    active.recover_measurement { raise 'substituted read policy' }
    expect(samples.size).to eq(1)
    allow(Legion::Gaia).to receive(:private_capability?).with(capability: :read).and_return(true)
    Legion::Gaia::BondRegistry.record_bond_state!(identity: person, state: :revoked)
    active.recover_measurement { raise 'substituted owner policy' }
    expect(samples.size).to eq(1)
    expect(fingerprint).to be_nil
  end
end
