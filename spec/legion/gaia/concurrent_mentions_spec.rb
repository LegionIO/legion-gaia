# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'

RSpec.describe Legion::Gaia, 'concurrent references to existing facts' do
  include_context 'a verified GAIA partnership'

  let(:seed) { 'For every rehearsal, I need a short checklist before the audience arrives.' }
  let(:current) { 'Should the rehearsal checklist mention visible exit signs?' }
  let(:mention) { 'Where did we put the rehearsal checklist?' }
  let(:jobs) { [] }
  let(:during) { [] }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }

  before do
    runner = Legion::Extensions::Agentic::Learning::TurnJobs
    install_worker_principal
    allow(runner).to receive_messages(hosted?: true, available?: true)
    allow(runner).to receive(:submit) do |operation:, **|
      jobs << operation
      { success: true, status: :queued }
    end
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      input = Legion::JSON.load(messages.last.fetch(:content))
      during.shift&.call if input[:human] == current
      narration(text: Legion::JSON.dump(proposal(input:)))
    end
    Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
    expect(observe(text: seed, id: 'first')).to include(observed: true, learned: true)
  end

  def observe(text:, id:, thread: 'hall', wait: true)
    Legion::Settings.with_overlay(gaia: { learning: { wait_for_interpretation: wait } }) do
      described_class.observe_turn(identity: person, conversation_id: thread, exchange_id: id, content: text,
                                   event_key: Digest::SHA256.hexdigest(id))
    end
  end

  def proposal(input:)
    return { checks: input[:candidates].map { |item| { ref: item[:ref], supported: true } } } if input[:candidates]

    turn = { domain: 'general', topic: 'rehearsal', cues: %w[rehearsal], relevant_ids: [],
             preferences: [], signals: [], concepts: [],
             direction: { check: '', countercheck: '', evidence: '', ref: '' } }
    if input[:human] == seed
      turn[:concepts] << { kind: 'need', topic: 'rehearsal', value: 'Audience arrival checklist for each rehearsal',
                           action: 'assert', scope: 'standing', ref: '', cues: %w[rehearsal audience],
                           source: 'explicit', confidence: 0.95, evidence: seed,
                           evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
                           review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
    elsif input[:human] == mention
      prior = input.fetch(:prior).find { |candidate| candidate[:kind] == 'need' }
      turn[:relevant_ids] << prior.fetch(:ref)
    end
    turn
  end

  def mention_in(thread:)
    before = store.read(identity: person)[:contexts].first.fetch(:knowledge)
    fast = observe(text: mention, id: 'other', thread:)
    expect(fast).to include(observed: true, learned: false, evidence_changes: [])
    after = store.read(identity: person)[:contexts].first.fetch(:knowledge)
    expect(before.keys.reject { |field| before[field] == after[field] }).to contain_exactly(:episodes, :seen)
  end

  [true, false].each do |wait|
    it "commits a pending #{wait ? 'inline' : 'queued'} interpretation after a mention elsewhere" do
      during << -> { mention_in(thread: 'ticket-office') }
      answer = observe(text: current, id: 'current', wait:)
      expect(answer).to include(observed: true, interpretation_status: wait ? :interpreted : :queued)
      expect(jobs.shift.call).to include(success: true, status: :interpreted) unless wait
      expect(during).to be_empty
      expect(observe(text: current, id: 'current')).to include(observed: false, reason: :duplicate)
      restart
      expect(report[:observations]).to eq(3)
      expect(report[:concepts].size).to eq(1)
      expect(report.dig(:understanding, :interpreted)).to eq(3)
    end
  end

  it 'keeps the original offer eligible across an unrelated mention' do
    expect(observe(text: current, id: 'current')).to include(observed: true)
    offer = advice(id: 'current', thread: 'hall')
    scope = { advisory_id: offer.fetch(:advisory_id), identity: person, context_key: 'global',
              conversation_id: 'hall', exchange_id: 'current' }
    expect(described_class.advisory_current?(**scope)).to be(true)
    mention_in(thread: 'ticket-office')
    expect(described_class.advisory_current?(**scope)).to be(true)
    observe(text: 'I prefer detailed answers.', thread: 'ticket-office', id: 'changed')
    expect(described_class.advisory_current?(**scope)).to be(false)
  end

  it 'still rejects a changed antecedent in the same conversation' do
    during << -> { mention_in(thread: 'hall') }
    result = observe(text: current, id: 'current')
    expect(result).to include(observed: false, reason: :stale_interpretation)
    expect(report[:observations]).to eq(2)
    expect(observe(text: current, id: 'current')).to include(observed: true)
    expect(report[:observations]).to eq(3)
  end

  it 'interprets API turns inline on a host with Learning but no RBAC service' do
    hide_const('Legion::Rbac')
    expect(observe(text: current, id: 'current',
                   wait: false)).to include(observed: true, interpretation_status: :interpreted)
    expect(jobs).to be_empty
    expect(report.dig(:understanding, :interpreted)).to eq(2)
  end
end
