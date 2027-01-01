# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind::InteractionTrace do
  include_context 'a verified GAIA partnership'

  let(:memory) { Legion::Extensions::Agentic::Memory::Trace }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:turn) do
    { identity: person, conversation_id: SecureRandom.uuid, exchange_id: SecureRandom.hex(32),
      content: 'Check every shipment date. PRIVATE_SENTINEL', channel_id: :api, event_key: SecureRandom.hex(32) }
  end

  def contacts(owner: person)
    scope = Legion::Extensions::Agentic::Memory::Trace::Helpers::TraceScope.new(agent_id: agent, identity: owner)
    scope.rows(db: db).all.select { |row| Legion::JSON.load(row[:domain_tags]).include?('partner_interaction') }
  end

  def remaining(owner: person)
    store.read(identity: owner).fetch(:pending_ticks)
  end

  def unavailable
    allow(memory).to receive(:local_database).and_return(nil)
  end

  def restore
    allow(memory).to receive(:local_database).and_call_original
  end

  it 'distinguishes an accepted contact from its unavailable trace and commits the original receipt on restart' do
    unavailable
    result = Legion::Gaia.observe_turn(**turn)
    expect(result).to include(observed: true, learned: false, ingested: true, evidence_changes: [])
    expect(result[:interaction_trace]).to include(stored: false, durable: false, pending: true,
                                                  reason: :local_store_unavailable)
    expect(contacts).to be_empty
    sample = remaining.fetch(0)
    expect(Legion::JSON.dump(sample)).not_to include(person, 'PRIVATE_SENTINEL')
    restore
    restart
    3.times { Legion::Gaia.heartbeat }
    expect(remaining).to be_empty
    expect(contacts.size).to eq(1)
    contact = contacts.first
    payload = Legion::JSON.load(contact[:content])
    expect(payload).to include(identity: person, generation: sample[:generation], event_id: sample[:event],
                               conversation_id: turn[:conversation_id], exchange_id: turn[:exchange_id])
    expect(payload).not_to have_key(:emotional_context)
    expect(contact[:created_at].to_i).to eq(sample[:received_at])
    expect(contact[:content]).not_to include('PRIVATE_SENTINEL')
    expect(Legion::Gaia.observe_turn(**turn)).to include(observed: false, reason: :duplicate)
    restart
    3.times { Legion::Gaia.heartbeat }
    expect(contacts.size).to eq(1)
    expect(report[:observations]).to eq(1)
    expect(report.dig(:fingerprint, :model, :vocabulary_patterns, :observations)).to eq(1)
  end

  it 'recovers a lost acknowledgement without adding a second Memory row' do
    runner = Legion::Gaia.registry.runner_instances_for(identity: person).fetch(:Memory_Traces)
    allow(runner).to receive(:store_trace).and_wrap_original do |original, **fields|
      receipt = original.call(**fields)
      expect(receipt).to include(stored: true, durable: true)
      { stored: false, reason: :missing_acknowledgement }
    end
    result = Legion::Gaia.observe_turn(**turn)
    expect(result[:interaction_trace]).to include(stored: false, pending: true)
    expect(contacts.size).to eq(1)
    previous = contacts.first.slice(:trace_id, :created_at, :content)
    allow(runner).to receive(:store_trace).and_call_original
    3.times { Legion::Gaia.heartbeat }
    expect(remaining).to be_empty
    expect(contacts).to contain_exactly(include(previous))
  end

  it 'never retains a client label for automatic retry and requires a verified matching action' do
    custom = turn.merge(conversation_id: 'nonstandard-label', exchange_id: 'custom-action', project: 'orchard')
    unavailable
    expect(Legion::Gaia.observe_turn(**custom)).to include(observed: true)
    restore
    expect(Legion::JSON.dump(remaining)).not_to include('nonstandard-label', 'custom-action', 'orchard')
    restart
    3.times { Legion::Gaia.heartbeat }
    expect(remaining.first).to include(stage: 'measured')
    expect(contacts).to be_empty
    [custom.merge(content: 'Other text'), custom.merge(project: 'other'), custom.except(:event_key)].each do |input|
      expect(Legion::Gaia.observe_turn(**input)).to include(observed: false, reason: :duplicate)
      expect(contacts).to be_empty
    end
    result = Legion::Gaia.observe_turn(**custom)
    expect(result).to include(observed: false, learned: false, same_turn: true, reason: :duplicate)
    expect(result[:interaction_trace]).to include(stored: true, durable: true, pending: false)
    expect(remaining).to be_empty
    expect(contacts.size).to eq(1)
    expect(report[:observations]).to eq(1)
  end

  it 'cannot recover an erased or blocked owner even with the same external IDs as an allowed owner' do
    unavailable
    [person, 'gone', 'denied'].each do |owner|
      expect(Legion::Gaia.observe_turn(**turn, identity: owner)).to include(observed: true)
    end
    restore
    restart
    expect(Legion::Gaia.erase_private_mind!(identity: 'gone')).to include(erased: true)
    Legion::Gaia::BondRegistry.record_bond_state!(identity: 'denied', state: :revoked)
    6.times { Legion::Gaia.heartbeat }
    expect(contacts.size).to eq(1)
    expect(contacts(owner: 'denied')).to be_empty
    expect(contacts(owner: 'gone')).to be_empty
  end

  it 'backs off only the failed receipt without blocking a second owner after restart' do
    first, second = [person, 'second'].sort_by { |owner| store.owner_key(identity: owner) }
    unavailable
    [first, second].each do |owner|
      result = Legion::Gaia.observe_turn(**turn, identity: owner)
      expect(result[:interaction_trace]).to include(pending: true)
    end
    restore
    restart
    unavailable
    Legion::Gaia.heartbeat
    restore
    Legion::Gaia.heartbeat
    retry_at = remaining(owner: first).first.dig(:trace, :retry_at)
    expect(retry_at).to be > Time.now.to_i
    expect(remaining(owner: second)).to be_empty
    expect(contacts(owner: second).size).to eq(1)
    restart
    4.times { Legion::Gaia.heartbeat }
    expect(contacts(owner: first)).to be_empty
    allow(Time).to receive(:now).and_return(Time.at(retry_at).utc)
    4.times { Legion::Gaia.heartbeat }
    expect(contacts(owner: first).size).to eq(1)
    expect(contacts(owner: second).size).to eq(1)
    expect(remaining(owner: first)).to be_empty
  end

  it 'preserves the oldest unacknowledged event and accepts new writes at capacity after recovery' do
    Legion::Settings.with_overlay(gaia: { learning: { context: { pending_measurements: 1 } } }) do
      unavailable
      expect(Legion::Gaia.observe_turn(**turn)[:interaction_trace]).to include(pending: true)
      original = remaining.first.fetch(:event)
      rejected = Legion::Gaia.observe_turn(**turn, exchange_id: SecureRandom.uuid, event_key: SecureRandom.hex(32))
      expect(rejected).to include(learned: false, observed: true, evidence_changes: [])
      expect(rejected[:interaction_trace]).to include(stored: false, pending: false, reason: :trace_capacity)
      restore
      resumed = Legion::Gaia.observe_turn(**turn, exchange_id: SecureRandom.uuid, event_key: SecureRandom.hex(32))
      expect(resumed[:interaction_trace]).to include(stored: true, durable: true, pending: false)
      expect(remaining).to contain_exactly(include(event: original, stage: 'measured'))
      6.times { Legion::Gaia.heartbeat }
      expect(remaining).to be_empty
      expect(contacts.size).to eq(2)
      expect(report[:observations]).to eq(3)
      expect(report.dig(:fingerprint, :model, :vocabulary_patterns, :observations)).to eq(3)
    end
  end
end
