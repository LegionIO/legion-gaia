# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind::BondEvidence do
  include_context 'a verified GAIA partnership'

  let(:bonds) { Legion::Gaia::BondRegistry }

  def accept(person:, action:, channel: :api, **)
    result = Legion::Gaia.observe_turn(
      identity: person, conversation_id: 'thread', exchange_id: action, channel_id: channel,
      content: 'Please check the release notes.', **
    )
    expect(result).to include(observed: true)
    bonds.entry(identity: person)
  end

  def state_for(person:)
    store = Legion::Gaia::Mind::Store.new(database: db, agent_id: agent)
    store.read(identity: person)
  end

  def load_automatic_snapshot(person:, generation:, revision:)
    payload = { bond: :partner, strength: 1.0, observation_revision: revision, automatic: true,
                observation_generation: generation, last_reinforced: Time.now.utc.iso8601,
                channel_identity: 'prior-destination', priority: :primary }
    row = Legion::Gaia::TrackerPersistence.snapshot_entry(identity: person, payload: payload,
                                                          tags: Legion::Gaia::BondRegistry::TO_APOLLO_TAGS)
    tracker = double('private tracker', gaia_entries: { success: true, results: [row] })
    expect(bonds.from_apollo(store: tracker)).to be(true)
  end

  it 'earns the same familiarity in either contact order without appointing a primary recipient' do
    pair = %w[first second]
    projections = [pair, pair.reverse].map.with_index do |order, index|
      restart(id: 'other-instance') if index.positive?
      order.to_h do |identity|
        initial = accept(person: identity, action: 'first', project: 'project-one')
        expect(initial).to include(origin: :provisional, bond: :unknown, priority: :normal, reinforcement_count: 1)
        expect(bonds.partner?(identity: identity)).to be(false)
        final = accept(person: identity, action: 'second', project: 'project-two')
        expect(final).to include(origin: :earned, bond: :partner, role: :partner, reinforcement_count: 2)
        expect(bonds.partner?(identity: identity)).to be(true)
        expect(bonds.partner_entry).to be_nil
        [identity, final.slice(:strength, :role, :reinforcement_count)]
      end
    end
    expect(projections.first).to eq(projections.last)
    expect(projections.first.values.uniq.size).to eq(1)
  end

  it 'never routes proactive work to an earned contact ahead of an explicit owner' do
    bonds.register(identity: 'primary', bond: :partner, strength: 0.8, priority: :primary,
                   channel_identity: 'destination')
    6.times { |index| accept(person: person, action: "event-#{index}") }
    expect(bonds.partner?(identity: person)).to be(true)
    expect(bonds.partner_entry).to include(identity: 'primary', channel_identity: 'destination')
    restart
    expect(bonds.partner_entry).to include(identity: 'primary', channel_identity: 'destination')
    expect(bonds.partner?(identity: person)).to be(true)
  end

  it 'applies a channel boost only on the first independent channel, including after restart' do
    rate = Legion::Settings[:gaia][:partner]
    score = rate.fetch(:prior_strength)
    %i[api api cli api cli].each_with_index do |channel, index|
      restart if index == 3
      entry = accept(person: person, action: "event-#{index}", channel: channel)
      weight = report.fetch(:imprint).fetch(:multiplier)
      weight *= rate.fetch(:corroboration_weight) if index == 2
      score += rate.fetch(:r_amount) * (1 - score) * weight
      expect(entry[:strength]).to be_within(0.000001).of(score)
    end
    expect(state_for(person: person)[:bond_evidence]).to include(revision: 5, channels: %w[api cli])
  end

  it 'does not assign a role or reinforcement from a pipeline callback, duplicate, or blocked identity' do
    caller = { requested_by: { type: :human, principal_id: person } }
    expect(Legion::Gaia.observe_from_pipeline(caller: caller, exchange_id: 'first')).to include(observed: true)
    expect(bonds.entry(identity: person)).to be_nil
    first = accept(person: person, action: 'first')
    expect(Legion::Gaia.observe_turn(identity: person, conversation_id: 'thread', exchange_id: 'first',
                                     content: 'Please check the release notes.')).to include(reason: :duplicate)
    expect(bonds.reinforce(identity: person, new_channel: true, multiplier: 100)).to eq(first)
    expect(bonds.entry(identity: person)).to eq(first)
    bonds.record_bond_state!(identity: person, state: :revoked)
    expect(bonds.partner?(identity: person)).to be(false)
    expect(bonds.observe_committed!(identity: person, event_id: 'ignored', generation: 'none',
                                    channel_id: :teams, channel_identity: 'other')).to be_nil
  end

  it 'accepts only the committed event and generation, never a score or revision supplied by a caller' do
    initial = accept(person: person, action: 'first')
    state = state_for(person: person)
    event = state.dig(:bond_evidence, :last_event)
    generation = state[:generation]
    options = { identity: person, channel_id: :teams, channel_identity: 'destination', strength: 1, revision: 70 }
    unrelated = Legion::Gaia::Mind::Store.new(database: db, agent_id: 'another-instance')
    expect(bonds.restore_familiarity!(store: unrelated)).to be_nil
    expect(bonds.restore_familiarity!(store: nil)).to be_nil
    expect(bonds.observe_committed!(**options, event_id: 'invented', generation: generation)).to be_nil
    expect(bonds.observe_committed!(**options, event_id: event, generation: 'foreign')).to be_nil
    expect(bonds.observe_committed!(**options, event_id: event, generation: generation)).to eq(initial)
    expect(bonds.entry(identity: person)).to eq(initial)
    expect(bonds.partner_entry).to be_nil
  end

  it 'restores a first committed turn even if the process lost the live bond before its first flush' do
    allow(bonds).to receive(:observe_committed!).and_raise(IOError, 'projection interrupted')
    result = Legion::Gaia.observe_turn(identity: person, conversation_id: 'thread',
                                       exchange_id: 'one', content: 'Please check the notes.')
    expect(result).to include(observed: true)
    expect(bonds.all_bonds).to be_empty
    allow(bonds).to receive(:observe_committed!).and_call_original
    restart
    expect(bonds.entry(identity: person)).to include(observation_revision: 1, reinforcement_count: 1)
    expect(bonds.entry(identity: 'another')).to be_nil
    second = accept(person: person, action: 'two')
    expect(second).to include(observation_revision: 2, reinforcement_count: 2, origin: :earned)
    restart(id: 'another-instance')
    expect(bonds.entry(identity: person)).to be_nil
  end

  it 'reconciles an older tracker snapshot from the owner ledger without a second increment' do
    accept(person: person, action: 'one')
    restart
    allow(bonds).to receive(:observe_committed!).and_raise(IOError, 'projection interrupted')
    result = Legion::Gaia.observe_turn(identity: person, conversation_id: 'thread',
                                       exchange_id: 'two', content: 'Verify the migration.')
    expect(result).to include(observed: true)
    allow(bonds).to receive(:observe_committed!).and_call_original
    restart
    expected = state_for(person: person).fetch(:bond_evidence)
    expect(bonds.entry(identity: person)).to include(reinforcement_count: 2, strength: expected[:strength])
    restart
    expect(bonds.entry(identity: person)).to include(reinforcement_count: 2, strength: expected[:strength])
  end

  it 'does not restore an automatic partner from an Apollo score alone, including a failed owner read' do
    load_automatic_snapshot(person: person, generation: 'a' * 64, revision: 70)
    expect(bonds.partner?(identity: person)).to be(false)
    expect(bonds.entry(identity: person)).to be_nil
    expect(bonds.all_bonds).to be_empty
    expect(bonds.to_apollo_entries).to be_empty

    accept(person: person, action: 'now')
    accept(person: person, action: 'again')
    expect(bonds.partner?(identity: person)).to be(true)
    local = Legion::Data::Model::Local::Gaia::Mind.on(database: db)
    local.update(snapshot: 'broken')
    Legion::Gaia.refresh_bootstrap
    expect(bonds.partner?(identity: person)).to be(false)
    expect(bonds.entry(identity: person)).to be_nil
    expect(bonds.partner_entry).to be_nil
  end

  it 'replaces stale higher and equal revisions with current owner evidence after rotation' do
    contact = accept(person: person, action: 'now')
    [1, 70].each do |revision|
      load_automatic_snapshot(person: person, generation: 'a' * 64, revision: revision)
      restored = bonds.entry(identity: person)
      expect(restored).to include(observation_revision: 1, reinforcement_count: 1, origin: :provisional,
                                  strength: contact[:strength], channel_identity: nil, priority: :normal)
      expect(restored[:observation_generation]).to eq(state_for(person: person).fetch(:generation))
      expect(bonds.partner_entry).to be_nil
    end
  end

  it 'requires explicit owner strength and delivery destination on a later manual registration' do
    accept(person: person, action: 'first')
    accept(person: person, action: 'second')
    bonds.record_channel(identity: person, channel_id: :teams, channel_identity: 'unsolicited-target')
    bonds.register(identity: person, role: :partner, priority: :primary)
    expect(bonds.entry(identity: person)).to include(strength: 0.0, channel_identity: nil)
    expect(bonds.partner_entry).to be_nil
  end

  it 'hides a cached automatic score and avoids durable reads when the read grant is withdrawn' do
    accept(person: person, action: 'one')
    accept(person: person, action: 'two')
    expect(bonds.partner?(identity: person)).to be(true)
    allow(Legion::Gaia).to receive(:private_capability?).and_call_original
    allow(Legion::Gaia).to receive(:private_capability?).with(capability: :read).and_return(false)
    expect(bonds.entry(identity: person)).to be_nil
    expect(bonds.entry(identity: 'unknown')).to be_nil
    expect(bonds.partner?(identity: person)).to be(false)
    expect(bonds.reinforce(identity: person)).to be_nil
    expect(bonds.record_channel(identity: person, channel_id: :teams)).to be_nil
    expect(bonds.all_bonds).to be_empty
    expect(bonds.to_apollo_entries).to be_empty
    allow(Legion::Gaia).to receive(:private_capability?).with(capability: :read).and_return(true)
    expect(bonds.entry(identity: person)).to include(last_channel: :api, reinforcement_count: 2)
  end

  it 'restores the same owner binding when Apollo becomes available after boot' do
    expect(Legion::Gaia.shutdown).to include(stopped: true)
    Legion::Apollo::Local.shutdown
    Legion::Gaia.boot(agent_id: agent)
    expect(Legion::Gaia.status).to include(learning_ready: false)
    Legion::Apollo::Local.start
    Legion::Gaia.heartbeat
    expect(Legion::Gaia.status).to include(learning_ready: true)
    expect(accept(person: person, action: 'first')).to include(reinforcement_count: 1)
    expect(accept(person: person, action: 'second')).to include(origin: :earned)
    restart
    expect(Legion::Gaia.calibration_runner_for(identity: person, create: false)).not_to be_nil
    expect(bonds.entry(identity: person)).to include(reinforcement_count: 2)
  end

  it 'can resume from a pause, deferred read grant or disabled coldstart without a second restart' do
    policies = [{ gaia: { learning: { enabled: false } } },
                { extensions: { coldstart: { enabled: false } } },
                { extensions: { extinction: { blocked_at: { read: 0 } } } }]
    policies.each_with_index do |policy, index|
      expect(Legion::Gaia.shutdown).to include(stopped: true)
      Legion::Settings.with_overlay(**policy) { Legion::Gaia.boot(agent_id: "test-#{index}") }
      expect(accept(person: person, action: 'first')).to include(origin: :provisional, reinforcement_count: 1)
    end
  end

  it 'validates owner evidence before exposing a learned score and accepts older snapshots' do
    expect(described_class.valid?(state: { observations: 2 })).to be(true)
    accept(person: person, action: 'first')
    state = state_for(person: person)
    evidence = state.fetch(:bond_evidence)
    expect(evidence[:last_event]).to match(/\A[a-f0-9]{64}\z/)
    expect(evidence.to_s).not_to include(person, 'Please check', 'thread')
    [{ last_event: 'bad' }, { strength: 10 }, { channels: %w[api api] }, { channels: ['invented'] },
     { revision: 2 }, { unexpected: 'field' }, { last_reinforced: -1 }].each do |change|
      expect(described_class.valid?(state: state.merge(bond_evidence: evidence.merge(change)))).to be(false)
    end
  end

  it 'enables time decay only by policy and applies each elapsed period once' do
    first = { strength: 0.8, last_reinforced: 10, now: 130 }
    expect(described_class.projected_strength(**first)).to eq(0.8)
    policy = { identity_decay_interval_seconds: 60, identity_decay_rate: 0.1 }
    Legion::Settings.with_overlay(gaia: { partner: policy }) do
      2.times { expect(described_class.projected_strength(**first)).to be_within(0.000001).of(0.648) }
      expect(described_class.projected_strength(**first, now: 5)).to eq(0.8)
      state = { observations: 2, bond_evidence: first.except(:now).merge(channels: ['api'], last_event: 'a' * 64) }
      after = described_class.advance!(state: state, token: 'b' * 64, channel_id: :api, direct_address: false,
                                       imprint: { multiplier: 1 }, now: 130)
      expect(after[:strength]).to be_within(0.000001).of(0.6832)
      expect(after[:last_reinforced]).to eq(130)
    end
  end
end
