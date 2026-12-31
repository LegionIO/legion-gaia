# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::BondRegistry do
  before { described_class.reset! }
  after { described_class.reset! }

  it 'applies the same threshold and revocation to the Legion LLM advisory callback' do
    described_class.register(identity: 'new-reader', bond: :partner, strength: 0.1)
    expect(described_class.partner?(identity: 'new-reader')).to be(false)
    expect(described_class.partner?('new-reader')).to be(false)
    described_class.register(identity: 'reader', bond: :partner, strength: 0.8)
    expect(described_class.partner?(identity: 'reader')).to be(true)
    expect(described_class.partner?('reader')).to be(true)
    described_class.record_bond_state!(identity: 'reader', state: :revoked)
    expect(described_class.partner?(identity: 'reader')).to be(false)
    expect(described_class.partner?('reader')).to be(false)
  end

  it 'rejects ambiguous or missing callback identities without looking up nil or false' do
    expect(described_class).not_to receive(:blocked?)
    expect(described_class).not_to receive(:entry)
    [nil, false].each do |identity|
      expect(described_class.partner?(identity)).to be(false)
      expect(described_class.partner?(identity: identity)).to be(false)
    end
    calls = [-> { described_class.partner? }, -> { described_class.partner?('reader', identity: 'reader') },
             -> { described_class.partner?(nil, identity: nil) }, -> { described_class.partner?('one', 'two') }]
    calls.each { |call| expect(&call).to raise_error(ArgumentError) }
  end

  it 'preserves accumulated evidence and origin on repeated channel registration' do
    described_class.register(identity: 'alice', bond: :partner, strength: 0.7, origin: :earned)
    described_class.reinforce(identity: 'alice')
    before = described_class.entry(identity: 'alice')
    described_class.register(identity: 'alice', bond: :partner, strength: 0.1,
                             channel_identity: 'U123', last_channel: :slack)
    expect(described_class.entry(identity: 'alice')).to include(before.slice(:strength, :since, :origin,
                                                                             :reinforcement_count))
    expect(described_class.channel_identity(identity: 'alice')).to eq('U123')
  end

  it 'returns detached state rather than allowing consumers to mutate live bonds' do
    described_class.register(identity: 'alice', bond: :partner, strength: 0.8)
    value = described_class.entry(identity: 'alice')
    value[:identity].replace('bob')
    value[:strength] = 0.0
    expect(described_class.partner?(identity: 'alice')).to be true
    expect(described_class.all_bonds.first[:identity]).to eq('alice')
  end

  it 'earns a provisional relationship through reinforcement with diminishing returns' do
    described_class.register(identity: 'alice', bond: :partner, strength: 0.55)
    described_class.reinforce(identity: 'alice')
    expect(described_class.partner?(identity: 'alice')).to be false
    described_class.reinforce(identity: 'alice')
    expect(described_class.entry(identity: 'alice')).to include(origin: :earned, reinforcement_count: 2)
    expect(described_class.partner?(identity: 'alice')).to be true
    30.times { described_class.reinforce(identity: 'alice', direct_address: true, new_channel: true, multiplier: 3.0) }
    expect(described_class.entry(identity: 'alice')[:strength]).to be_between(0.6, 1.0)
  end

  it 'decays strength without resetting relationship history' do
    described_class.register(identity: 'alice', bond: :partner, strength: 0.8, origin: :earned)
    before = described_class.entry(identity: 'alice')
    described_class.apply_decay
    expect(described_class.entry(identity: 'alice')[:strength]).to be < before[:strength]
    expect(described_class.entry(identity: 'alice')).to include(before.slice(:since, :origin))
  end

  it 'never re-registers or recommends a blocked relationship' do
    described_class.register(identity: 'alice', bond: :partner, strength: 0.8)
    described_class.record_bond_state!(identity: 'alice', state: :revoked)
    expect(described_class.register(identity: 'alice', bond: :partner, strength: 1.0)).to be_nil
    expect(described_class.reinforce(identity: 'alice')).to be_nil
    expect(described_class.partner?(identity: 'alice')).to be false
    expect(described_class.partner_entry).to be_nil
  end

  it 'chooses the latest valid snapshot deterministically and preserves original timestamps' do
    allow(Legion::Gaia).to receive(:agent_id).and_return('primary')
    agent = Legion::Gaia::TrackerPersistence.agent_tag
    key = Legion::Gaia::TrackerPersistence.identity_tag(identity: 'alice')
    old = { identity: 'alice', identity_key: key, agent_tag: agent,
            bond: :partner, origin: :earned, strength: 0.7, since: '2020-01-01T00:00:00Z' }
    current = old.merge(strength: 0.9, reinforcement_count: 20, last_reinforced: '2026-01-01T00:00:00Z')
    rows = [
      { id: 2, content: Legion::JSON.dump(current), updated_at: '2026-01-02' },
      { id: 1, content: Legion::JSON.dump(old), updated_at: '2026-01-01' },
      { id: 3, content: '{invalid', updated_at: '2026-01-03' },
      { id: 4, content: Legion::JSON.dump(current.merge(strength: 'invalid')), updated_at: '2026-01-04' },
      { id: 5, content: Legion::JSON.dump(current.merge(identity_key: 'another-owner')), updated_at: '2026-01-05' }
    ]
    rows.each do |row|
      row.merge!(tags: Legion::Gaia::BondRegistry::TO_APOLLO_TAGS + [key, agent],
                 source_channel: 'gaia', access_scope: 'private')
    end
    store = double('local store')
    allow(store).to receive(:gaia_entries).with(tags: Legion::Gaia::BondRegistry::LIFECYCLE_TAGS + [agent])
                                          .and_return(success: true, results: [])
    allow(store).to receive(:gaia_entries).with(tags: Legion::Gaia::BondRegistry::TO_APOLLO_TAGS + [agent])
                                          .and_return(success: true, results: rows)
    expect(described_class.from_apollo(store: store)).to be true
    expect(described_class.entry(identity: 'alice')).to include(
      strength: 0.9, origin: :earned, reinforcement_count: 20,
      since: Time.utc(2020, 1, 1), last_reinforced: Time.utc(2026, 1, 1)
    )
    expect(described_class.dirty?).to be false
  end

  it 'uses the merged partner settings when weighting reinforcement and checking eligibility' do
    overrides = { partner_threshold: 0.8, r_amount: 0.2, direct_address_weight: 2.0, corroboration_weight: 1.5 }
    Legion::Settings.with_overlay(gaia: { partner: overrides }) do
      described_class.register(identity: 'alice', bond: :partner, strength: 0.6, future_signal: :unused)
      expect(described_class.partner?(identity: 'alice', trace_id: 'trace')).to be false
      result = described_class.reinforce(identity: 'alice', direct_address: true, new_channel: true)
      expect(result[:strength]).to be_within(0.0001).of(0.84)
      expect(described_class.partner?(identity: 'alice')).to be true
    end
  end

  it 'discards a delayed snapshot if the owner is erased during deserialization' do
    allow(Legion::Gaia).to receive(:agent_id).and_return('primary')
    described_class.register(identity: 'reader', bond: :partner, strength: 0.8)
    rows = described_class.to_apollo_entries
    store = double('private store', gaia_entries: { success: true, results: rows })
    allow(described_class).to receive(:deserialize_bond).and_wrap_original do |method, **args|
      value = method.call(**args)
      described_class.record_bond_state!(identity: 'reader', state: :terminating)
      described_class.erase_partner!(identity: 'reader')
      value
    end
    expect(described_class.from_apollo(store: store)).to be(true)
    expect(described_class.terminating?(identity: 'reader')).to be(true)
    expect(described_class.entry(identity: 'reader')).to be_nil
    expect(described_class.to_apollo_entries).to be_empty
  end

  it 'does not let a delayed lifecycle read reopen a newer failed hydration' do
    store = double('private store')
    allow(store).to receive(:gaia_entries) do
      expect(described_class.hydrate_lifecycle(store: nil)).to be(false)
      { success: true, results: [] }
    end
    expect(described_class.hydrate_lifecycle(store: store)).to be(false)
    expect(described_class.lifecycle_ready?).to be(false)
    expect(described_class.register(identity: 'reader', bond: :partner)).to be_nil
  end

  it 'rechecks the barrier when an owner is revoked during a private owner lookup' do
    described_class.record_bond_state!(identity: 'other', state: :revoked)
    allowed = described_class.authorized_owner? do |identity|
      described_class.record_bond_state!(identity: 'reader', state: :revoked)
      identity == 'reader'
    end
    expect(allowed).to be(false)
    expect(described_class.blocked?(identity: 'reader')).to be(true)
  end

  it 'propagates programmer errors without reopening the relationship when hydration is interrupted' do
    store = double('private store')
    allow(store).to receive(:gaia_entries).and_raise(ArgumentError, 'unknown keyword')
    expect { described_class.hydrate_lifecycle(store: store) }.to raise_error(ArgumentError, 'unknown keyword')
    expect(described_class.blocked?(identity: 'alice')).to be true
  end

  it 'fails closed when lifecycle barriers cannot be loaded' do
    store = double('unavailable store', gaia_entries: { success: false })
    expect(described_class.from_apollo(store: store)).to be false
    expect(described_class.register(identity: 'new-person', bond: :partner)).to be_nil
    expect(described_class.blocked?(identity: 'anyone')).to be true
  end

  it 'blocks unknown lifecycle state with no store and recovers when the store becomes available' do
    expect(described_class.hydrate_lifecycle(store: nil)).to be false
    expect(described_class.lifecycle_ready?).to be false
    expect(described_class.register(identity: 'alice', bond: :partner)).to be_nil
    store = double('available store', gaia_entries: { success: true, results: [] })
    expect(described_class.hydrate_lifecycle(store: store)).to be true
    expect(described_class.lifecycle_ready?).to be true
    expect(described_class.register(identity: 'alice', bond: :partner)[:identity]).to eq('alice')
  end
end
