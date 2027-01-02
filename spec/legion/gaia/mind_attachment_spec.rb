# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind::Attachment do
  include_context 'a verified GAIA partnership'

  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:start) { Time.utc(2026, 1, 5, 12) }

  def contact(id:, who: person, project: nil, **)
    Legion::Gaia.observe_turn(identity: who, conversation_id: 'conversation', exchange_id: id,
                              content: 'Consider the release checks.', project: project, channel_id: :api)
  end

  def reflection(who: person, key: 'global', **)
    Legion::Gaia.attachment_reflection(identity: who, context_key: key)
  end

  def candidate_count(now:, **)
    Legion::Gaia.send(:check_partner_absence, handlers: Legion::Gaia.registry.phase_handlers, now: now)
  end

  def pattern(who: person, key: 'global', **)
    Legion::Extensions::Agentic::Memory::Trace::Client.new.contact_pattern(
      agent_id: agent, identity: who, context_key: key, generation: Legion::Gaia.partner_scope(identity: who)
    )
  end

  def establish_contacts(who: person, spacing: 60, **)
    4.times do |step|
      allow(Time).to receive(:now).and_return(start + (step * spacing))
      expect(contact(id: "event-#{step}", who: who)).to include(observed: true)
    end
  end

  it 'hydrates scoped reflection from the accepted turn across restart and keeps calibration separate' do
    Legion::Gaia::BondRegistry.register(identity: 'other', role: :partner, strength: 1.0)
    expect(reflection(who: 'other')).to include(reason: :no_contact)
    expect(contact(id: 'one')).to include(observed: true)
    expect(contact(id: 'one')).to include(observed: false, reason: :duplicate)
    expect(contact(id: 'two', project: 'project')).to include(observed: true)
    digest = store.digest(parts: %w[project project])
    expect(reflection(key: digest).dig(:partner_bond, :interaction_count)).to eq(1)
    expect(reflection(key: store.digest(parts: %w[project elsewhere]))).to include(reason: :no_contact)
    expected = reflection
    expect(expected).to include(success: true, bonds_reflected: 1)
    expect(expected[:partner_bond]).to include(interaction_count: 1, absence_exceeds_pattern: false)

    restart
    expect(reflection).to eq(expected)
    expect(reflection(who: 'other')).to include(reason: :no_contact)
    runners = Legion::Gaia.registry.runner_instances_for(identity: person)
    expect(runners[:Social_Calibration]).not_to be_nil
    handler = Legion::Gaia.registry.phase_handlers_for(identity: person).fetch(:partner_reflection)
    signal = { identity: person, source_type: :human_direct, context_key: digest,
               conversation_id: 'conversation', exchange_id: 'two' }
    result = handler.call(state: {}, signals: [signal], prior_results: {}, identity: person)
    expect(result).to include(status: :completed, meaningful: true, provider: :Social_Attachment)
    expect(result[:partner_bond]).to include(interaction_count: 1)
    expect(result.to_s).not_to include(person, digest, agent)

    restart(id: 'another-installation')
    expect(reflection).to include(reason: :no_contact)
  end

  it 'uses only an authorized, matching contact for action selection and never a prior bond' do
    expect(contact(id: 'one')).to include(observed: true)
    signal = { identity: person, source_type: :human_direct, context_key: 'global',
               conversation_id: 'conversation', exchange_id: 'one' }
    context = { identity: person, signals: [signal],
                prior_results: { partner_reflection: { partner_bond: { stage: :deep } } } }
    wiring = Legion::Gaia::PhaseWiring
    expect(wiring.bond_state_from(ctx: context).dig(:partner_bond, :stage)).to eq(:initial)
    expect(wiring.bond_state_from(ctx: context.merge(signals: []))).to include(status: :skipped)
    foreign = context.merge(signals: [signal.merge(identity: 'different')])
    expect(wiring.bond_state_from(ctx: foreign)).to include(status: :skipped)
    stale = context.merge(signals: [signal.merge(exchange_id: 'unrelated')])
    expect(wiring.bond_state_from(ctx: stale)).to include(reason: :stale_contact)
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
      expect(wiring.bond_state_from(ctx: context)).to include(status: :unavailable)
    end
    Legion::Gaia::BondRegistry.record_bond_state!(identity: person, state: :revoked)
    expect(reflection).to include(status: :unavailable)
    expect(wiring.bond_state_from(ctx: context)).not_to have_key(:partner_bond)
  end

  it 'rolls back a failed update and rejects a snapshot moved into another project' do
    runner = Legion::Gaia.registry.attachment_for(identity: person)
    allow(runner).to receive(:update_attachment).and_return(success: false)
    expect(contact(id: 'one')).to include(observed: false)
    expect(reflection).to include(reason: :no_contact)
    allow(runner).to receive(:update_attachment).and_call_original
    expect(contact(id: 'one')).to include(observed: true)
    expect(contact(id: 'two', project: 'project')).to include(observed: true)
    state = store.read(identity: person)
    expect(state[:observations]).to eq(2)
    global = state[:contexts].find { |row| row[:key] == 'global' }
    project = state[:contexts].find { |row| row[:key] != 'global' }
    project[:attachment] = global[:attachment]
    expect(described_class.valid?(state: state)).to be(false)
  end

  it 'uses real accepted contacts and records one candidate per unusual gap without issuing a notification' do
    establish_contacts
    establish_contacts(who: 'second', spacing: 90)
    expect(pattern).to include(success: true, sample_count: 4, intervals: [60.0, 60.0, 60.0])
    expect(pattern(who: 'second')[:intervals]).to eq([90.0, 90.0, 90.0])
    before = report[:observations]
    expect(Legion::Gaia.sensory_buffer).not_to receive(:push)
    expect(Legion::Gaia.proactive_dispatcher).not_to receive(:queue_intent)
    Legion::Settings.with_overlay(gaia: { absence: { enabled: false } }) do
      expect(candidate_count(now: start + 600)).to be_nil
    end

    Legion::Settings.with_overlay(gaia: { absence: { enabled: true, pattern_cache_ttl: 10 } }) do
      expect(candidate_count(now: start + 280)).to eq(0)
      expect(candidate_count(now: start + 301)).to eq(1)
      expect(candidate_count(now: start + 302)).to be_nil
      expect(candidate_count(now: start + 451)).to eq(1)
      expect(candidate_count(now: start + 5000)).to eq(0)
      expect(report[:observations]).to eq(before)
      restart
      expect(candidate_count(now: start + 6000)).to eq(0)
      expect(report[:observations]).to eq(before)
      expect(store.read(identity: person).dig(:contexts, 0, :absence_candidate,
                                              :contact_id)).to eq(pattern[:contact_id])
    end
  end

  it 'declines a candidate when the last trace is withdrawn before reservation' do
    establish_contacts
    rows = Legion::Data::Model::Local::Memory::Trace.on(database: db).where(trace_type: 'episodic')
    latest = rows.order(Sequel.desc(:created_at), Sequel.desc(:id)).get(:trace_id)
    client = Legion::Extensions::Agentic::Memory::Trace::Client.new
    expect(Legion::Gaia.mind).to receive(:reserve_gap?).once.and_wrap_original do |operation, **options|
      expect(client.delete_trace(identity: person, agent_id: agent, trace_id: latest)).to include(deleted: true)
      operation.call(**options)
    end
    Legion::Settings.with_overlay(gaia: { absence: { enabled: true } }) do
      expect(candidate_count(now: start + 600)).to eq(0)
      expect(store.read(identity: person)[:contexts].first).not_to have_key(:absence_candidate)
    end
  end

  it 'keeps the old anonymous check count as a scan delay, never as evidence of absence' do
    expect(contact(id: 'only')).to include(observed: true)
    Legion::Settings.with_overlay(gaia: { absence: { enabled: true, missed_checks: 2 } }) do
      expect(candidate_count(now: start + 600)).to be_nil
      expect(candidate_count(now: start + 600)).to eq(0)
      expect(store.read(identity: person)[:contexts].first).not_to have_key(:absence_candidate)
    end
  end

  it 'honors quiet periods, lifecycle withdrawal and thin evidence before checking elapsed gaps' do
    establish_contacts
    expect(contact(id: 'only', who: 'second')).to include(observed: true)
    Legion::Settings.with_overlay(gaia: { absence: { enabled: true, pattern_cache_ttl: 10 } }) do
      gate = Legion::Gaia.instance_variable_get(:@notification_gate).schedule_evaluator
      allow(gate).to receive(:quiet?).and_return(true)
      expect(candidate_count(now: start + 600)).to be_nil
      allow(gate).to receive(:quiet?).and_return(false)
      Legion::Gaia::BondRegistry.record_bond_state!(identity: person, state: :revoked)
      expect(candidate_count(now: start + 650)).to eq(0)
      expect(store.read(identity: 'second')[:contexts].first).not_to have_key(:absence_candidate)
    end
  end
end
