# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'

RSpec.describe Legion::Gaia::Mind::IdleSchedule, 'the first deferred observation' do
  include_context 'a verified GAIA partnership'
  include_context 'a deferred GAIA interpretation'

  let(:jobs) { [] }
  let(:admitted) { Time.now.utc }
  let(:need) { 'For every rehearsal, I need a checklist before the audience arrives.' }
  let(:later) { 'I need a seating plan for each concert.' }
  let(:neutral) { 'Is the weather clear now?' }

  before do
    @now = admitted
    allow(Time).to receive(:now) { @now }
    worker = Legion::Extensions::Agentic::Learning::TurnJobs
    install_worker_principal
    allow(worker).to receive_messages(hosted?: true, available?: true)
    allow(worker).to receive(:submit) do |operation:, **|
      jobs << operation
      { success: true, status: :queued }
    end
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      human = Legion::JSON.load(messages.last.fetch(:content)).fetch(:human)
      narration(text: Legion::JSON.dump(reading(human:)))
    end
  end

  def reading(human:, **)
    topic = human == later ? 'concert' : 'rehearsal'
    claim = { kind: 'need', action: 'assert', topic: topic, scope: 'standing', ref: '', cues: [topic],
              value: human == later ? 'Seating plan for each concert' : 'Audience arrival checklist for each rehearsal',
              source: 'explicit', confidence: 0.95, evidence: human,
              evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
              review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
    { domain: 'general', topic: topic, cues: [], relevant_ids: [], preferences: [], signals: [],
      concepts: human == neutral ? [] : [claim], direction: { check: '', countercheck: '', evidence: '', ref: '' } }
  end

  def queue_contact(id:, text:, **)
    result = Legion::Gaia.observe_turn(identity: person, conversation_id: id, exchange_id: id, content: text,
                                       event_key: Digest::SHA256.hexdigest(id), project: 'blue')
    expect(result).to include(observed: true, learned: false, interpretation_status: :queued)
    @now += 1
    jobs.last
  end

  def due_at(**)
    report(project: 'blue').dig(:activity, :dream, :next_due_at)
  end

  it 'uses the original signal once after a newer neutral conversation, including after restart' do
    first = queue_contact(id: 'first', text: need)
    second = queue_contact(id: 'second', text: neutral)
    expect(second.call).to include(success: true, status: :interpreted)
    expect(due_at).to be_nil
    expect(first.call).to include(success: true, status: :learned)
    due = (admitted + Legion::Settings[:extensions][:tick][:sentinel_to_dream_threshold]).iso8601(6)
    expect(due_at).to eq(due)
    expect(first.call).to include(status: :stale)
    restart
    expect(report(project: 'blue')[:observations]).to eq(2)
    expect(due_at).to eq(due)
    expect(report.dig(:activity, :dream, :next_due_at)).to be_nil
    expect(report(user: 'another', project: 'blue').dig(:activity, :dream, :next_due_at)).to be_nil
  end

  it 'does not replace a newer signal when independent evidence finishes out of order' do
    first = queue_contact(id: 'first', text: need)
    second = queue_contact(id: 'second', text: later)
    expect(second.call).to include(success: true, status: :learned)
    due = due_at
    expect(due).not_to be_nil
    expect(first.call).to include(success: true, status: :learned)
    expect(due_at).to eq(due)
    restart
    expect(due_at).to eq(due)
  end
end
