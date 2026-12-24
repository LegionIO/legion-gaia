# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'
require 'timeout'

RSpec.describe Legion::Gaia, 'the terminal status of a deferred turn' do
  include_context 'a verified GAIA partnership'

  let(:turn_jobs) { Legion::Extensions::Agentic::Learning::TurnJobs }
  let(:jobs) { [] }
  let(:human) { 'Necesito una guía de encuadernación para las tapas de lino. Prefiero respuestas breves.' }
  let(:claim) do
    { kind: 'need', action: 'assert', topic: 'encuadernación', value: 'Guía para encuadernación de tapas de lino',
      scope: 'standing', ref: '', cues: ['lino'], source: 'explicit', confidence: 0.96,
      evidence: human.split('. ').first }
  end
  let(:proposal) do
    style = { domain: 'verbosity', task: '', operation: 'set', value: 'concise', scope: 'standing',
              evidence: 'Prefiero respuestas breves.' }
    { domain: 'general', topic: claim[:topic], cues: [], relevant_ids: [],
      preferences: [style], signals: [], concepts: [claim] }
  end

  before do
    allow(turn_jobs).to receive_messages(hosted?: true, available?: true)
    allow(turn_jobs).to receive(:submit) do |operation:, **|
      jobs << operation
      { success: true, status: :queued }
    end
    allow(Legion::LLM).to receive(:started?).and_return(true)
  end

  def observe(id: 'one', text: human, **)
    described_class.observe_turn(identity: person, conversation_id: id, exchange_id: id,
                                 event_key: Digest::SHA256.hexdigest(id), content: text, **)
  end

  def fail_review
    allow(Legion::LLM).to receive(:structured) do |messages:, **|
      input = Legion::JSON.load(messages.first.fetch(:content))
      raise Timeout::Error if input.key?(:candidates)

      { valid: true, data: proposal }
    end
  end

  it 'records a terminal provider miss once and retains the literal instruction after reboot' do
    allow(Legion::LLM).to receive(:structured).and_raise(Legion::LLM::Errors::NoLaneAvailable)
    text = 'I prefer short answers.'
    expect(observe(text: text)).to include(observed: true, interpretation_status: :queued)
    expect(jobs.first.call).to include(success: false, status: :failed)
    expect(jobs.first.call).to include(success: false, status: :stale)
    restart
    expect(observe(text: text)).to include(observed: false, reason: :duplicate)
    expect(report).to include(observations: 1, preferences: { 'verbosity' => 'concise' }, concepts: [])
    expect(report[:understanding]).to include(status: 'offline', reason: 'provider_error', fallback: 1, interpreted: 0)
    expect(jobs.size).to eq(1)
    expect(Legion::LLM).to have_received(:structured).once
  end

  it 'distinguishes an unusable first answer from a provider timeout' do
    allow(Legion::LLM).to receive(:structured).and_return(valid: false, data: proposal)
    observe
    expect(jobs.first.call).to include(success: false, status: :failed)
    expect(report[:understanding]).to include(status: 'offline', reason: 'invalid_output')
    expect(report[:concepts]).to be_empty
    expect(report.dig(:activity, :dream, :reason)).to eq(:no_signal)
  end

  it 'uses the original contact time when deferred learning confirms the first evidence before Tick' do
    now = Time.now.utc
    allow(Time).to receive(:now) { now }
    allow(Legion::LLM).to receive(:structured).and_return(valid: true, data: proposal.merge(preferences: []))
    expect(observe).to include(observed: true, learned: false, interpretation_status: :queued)
    expect(report.dig(:activity, :dream, :reason)).to eq(:no_signal)
    due = (now + Legion::Settings[:extensions][:tick][:sentinel_to_dream_threshold]).iso8601(6)
    now += 1
    expect(jobs.first.call).to include(success: true, status: :learned)
    expect(report.dig(:activity, :dream, :next_due_at)).to eq(due)
    expect(jobs.first.call).to include(success: false, status: :stale)
    restart
    expect(report[:observations]).to eq(1)
    expect(report.dig(:activity, :dream, :next_due_at)).to eq(due)
  end

  %i[inline deferred].each do |mode|
    it "keeps only the grounded assertion after a #{mode} review timeout" do
      fail_review
      allow(turn_jobs).to receive(:hosted?).and_return(mode == :deferred)
      expect(observe(project: 'blue')).to include(observed: true, interpreted: false)
      if mode == :deferred
        expect(jobs.first.call).to include(success: false, status: :failed)
        expect(jobs.first.call).to include(success: false, status: :stale)
      end
      restart
      summary = report(project: 'blue')
      expect(summary).to include(observations: 1, preferences: {}, goals: [])
      expect(summary[:understanding]).to include(status: 'partial', reason: 'timeout', fallback: 1, interpreted: 0)
      expect(summary[:concepts]).to contain_exactly(include(kind: 'need', topic: claim[:topic], scope: 'project'))
      expect(summary[:concepts].first[:evidence_ids].size).to eq(1)
      expect(report[:concepts]).to be_empty
      expect(Legion::LLM).to have_received(:structured).twice
    end
  end

  it 'keeps the most recent status when an older conversation fails later' do
    observe(id: 'first')
    observe(id: 'second')
    empty = proposal.merge(preferences: [], concepts: [])
    allow(Legion::LLM).to receive(:structured).and_return(valid: true, data: empty)
    expect(jobs.last.call).to include(success: true)
    allow(Legion::LLM).to receive(:structured).and_raise(Timeout::Error)
    expect(jobs.first.call).to include(success: false, status: :failed)
    expect(report[:observations]).to eq(2)
    expect(report[:understanding]).to include(status: 'interpreted', reason: nil, fallback: 1, interpreted: 1)
  end

  it 'rejects a partial result carrying a setting, a borrowed vote or an unknown reason' do
    observe
    candidates = [
      { reason: :timeout, turn: proposal },
      { reason: :provider_error, turn: proposal.merge(preferences: [], concepts: [claim.merge(action: 'support')]) },
      { reason: :provider_error, turn: proposal.merge(preferences: [], concepts: [claim.merge(approach: 'draft')]) },
      { reason: human, turn: proposal.merge(preferences: [], concepts: []) }
    ]
    candidates.each do |fields|
      allow(Legion::Gaia::Mind::Reasoning).to receive(:interpret) do |view:, **|
        view.slice(:policy, :revision, :conversation).merge(status: :partial, **fields)
      end
      expect(jobs.first.call).to include(success: false)
    end
    expect(report).to include(observations: 1, preferences: {}, concepts: [],
                              understanding: include(fallback: 1, interpreted: 0, reason: nil))
  end

  it 'does not restore an erased owner from a late provider failure' do
    observe
    allow(Legion::LLM).to receive(:structured) do
      expect(described_class.erase_private_mind!(identity: person)).to include(erased: true)
      raise Timeout::Error
    end
    expect(jobs.first.call).to include(success: false, status: :stale)
    expect(report[:available]).to be(false)
  end
end
