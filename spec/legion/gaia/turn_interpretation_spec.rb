# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'
require 'timeout'

RSpec.describe Legion::Gaia, 'the terminal status of a deferred turn' do
  include_context 'a verified GAIA partnership'
  include_context 'a deferred GAIA interpretation'

  let(:turn_jobs) { Legion::Extensions::Agentic::Learning::TurnJobs }
  let(:jobs) { [] }
  let(:human) { 'Necesito una guía de encuadernación para las tapas de lino. Prefiero respuestas breves.' }
  let(:claim) do
    { kind: 'need', action: 'assert', topic: 'encuadernación', value: 'Guía para encuadernación de tapas de lino',
      scope: 'standing', ref: '', cues: ['lino'], source: 'explicit', confidence: 0.96,
      evidence: human.split('. ').first,
      evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
      review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
  end
  let(:proposal) do
    style = { domain: 'verbosity', task: '', operation: 'set', value: 'concise', scope: 'standing',
              evidence: 'Prefiero respuestas breves.' }
    { domain: 'general', topic: claim[:topic], cues: [], relevant_ids: [],
      preferences: [style], signals: [], concepts: [claim],
      direction: { check: '', countercheck: '', evidence: '', ref: '' } }
  end

  before do
    install_worker_principal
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
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      input = Legion::JSON.load(messages.first.fetch(:content))
      raise Timeout::Error if input.key?(:candidates)

      narration(text: Legion::JSON.dump(proposal))
    end
  end

  %i[interpretation review commit].each do |boundary|
    it "rejects a cancelled job at #{boundary} without borrowing the replacement registration" do
      active = true
      calls = []
      allow(Legion::LLM).to receive(:chat) do |messages:, **|
        prompt = Legion::JSON.load(messages.first[:content])
        current = prompt[:candidates] ? :review : :interpretation
        calls << current
        active = false if current == boundary
        checks = Array(prompt[:candidates]).map { |item| { ref: item[:ref], supported: true } }
        narration(text: Legion::JSON.dump(current == :review ? { checks: checks } : proposal))
      end
      expect(observe).to include(observed: true, interpretation_status: :queued)
      if boundary == :commit
        allow(described_class.mind).to receive(:record_interpretation!).and_wrap_original do |write, **args|
          result = write.call(**args)
          active = false
          result
        end
      end
      expect(jobs.first.call(current: -> { active })).to include(success: false, status: :stale)
      expect(calls).to eq(boundary == :interpretation ? [:interpretation] : %i[interpretation review])
      restart
      expect(report).to include(observations: 1, concepts: [], preferences: {}, pursuits: [])
      expect(report[:understanding]).to include(fallback: 1, interpreted: 0)
      expect(report.dig(:activity, :dream, :reason)).to eq(:no_signal)
    end
  end

  context 'when learning finishes during a provider reply' do
    let(:input) { { conversation_id: 'one', exchange_id: 'one', context_key: 'global' } }
    let(:caller_info) { { requested_by: { type: :human, principal_id: person } } }
    let(:question) { 'How can I verify the OMP deployment before release?' }
    let(:check) { 'Does the OMP deployment preserve the existing reader contract?' }

    around do |example|
      Legion::Settings.with_overlay(gaia: { learning: { context: { max_directives: 1 } } }) { example.run }
    end

    before do
      Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
      allow(Legion::LLM).to receive(:started?).and_return(false)
      submit(text: 'I prefer detailed answers.', id: 'seed')
      allow(Legion::LLM).to receive(:started?).and_return(true)
      allow(Legion::Gaia).to receive(:tick_result_for).and_return(nil)
    end

    def prepare_reply(text:, before_dispatch: false)
      suggestion = { check:, countercheck: '', evidence: question, ref: '' }
      reading = proposal.merge(preferences: [])
      reading = reading.merge(concepts: [], topic: 'OMP', direction: suggestion) if text == question
      allow(Legion::LLM).to receive(:chat).and_return(narration(text: Legion::JSON.dump(reading)))
      expect(observe(text:)).to include(interpretation_status: :queued)
      expect(jobs.first.call).to include(success: true) if before_dispatch
      described_class.advise(caller: caller_info, **input)
    end

    def receipt(offer:)
      prompt = offer.fetch(:selected).fetch(:adjustments).find { |item| item[:field] == :system_prompt }
      input.merge(delivery_status: :sent, response_id: 'answer', adjustment_ids: [prompt.fetch(:adjustment_id)])
    end

    %i[direction need].each do |kind|
      it "preserves the exact earlier profile if the same job only adds a #{kind}" do
        text = kind == :direction ? question : claim.fetch(:evidence)
        offer = prepare_reply(text:)
        issuer = { advisory_id: offer[:advisory_id], identity: person }
        expect(offer[:system_prompt]).to include('detailed')
        expect(Legion::JSON.dump(offer)).not_to include(check)
        expect(jobs.first.call(current: -> { true })).to include(success: true)
        expect(described_class.advisory_current?(**issuer, **input)).to be(true)
        applied = receipt(offer:)
        expect(described_class.record_response_applied(**issuer, applied:)).to include(recorded: true, durable: true)
        expect(described_class.record_response_applied(**issuer, applied:)).to include(recorded: false)
        expect(observe(text:)).to include(observed: false, same_turn: true)
        replay = described_class.advise(caller: caller_info, same_turn: true, **input)
        expect(replay.fetch(:system_prompt)).to eq(offer[:system_prompt])
        expect(replay.fetch(:selected)).to include(delivered: true)
        expect(replay).not_to have_key(:partner_directives)
        expect(report[:observations]).to eq(2)
      end
    end

    it 'retains the original check on a retry until a matching delivery is confirmed' do
      original = prepare_reply(text: question, before_dispatch: true)
      expect(original.fetch(:partner_directives).map { |row| row[:text] }).to eq([check])
      expect(observe(text: question)).to include(observed: false, same_turn: true)
      repeated = described_class.advise(caller: caller_info, same_turn: true, **input)
      expect(repeated.fetch(:partner_directives).map { |row| row[:text] }).to eq([check])
      issuer = { advisory_id: repeated.fetch(:advisory_id), identity: person }
      expect(described_class.advisory_current?(**issuer, **input)).to be(true)
      expect(described_class.record_response_applied(**issuer, applied: receipt(offer: repeated))).to include(
        recorded: true, durable: true
      )
      delivered = described_class.advise(caller: caller_info, same_turn: true, **input)
      expect(delivered).not_to have_key(:partner_directives)
      expect(report[:observations]).to eq(2)
      expect(jobs.size).to eq(1)
    end

    it 'keeps the existing profile when the queued contact gains a confirmed task' do
      text = "Before the release I need a migration checklist.\n\nThe review should cover each migration step."
      need = claim.merge(topic: 'migration checklist', value: 'A migration checklist before the release',
                         cues: %w[release migration], evidence: text)
      reading = proposal.merge(domain: 'release_review', topic: need[:topic], cues: need[:cues], preferences: [],
                               concepts: [need])
      allow(Legion::LLM).to receive(:chat).and_return(narration(text: Legion::JSON.dump(reading)))
      expect(observe(text:)).to include(interpretation_status: :queued, task: 'general')
      offer = described_class.advise(caller: caller_info, **input)
      expect(jobs.first.call).to include(success: true, status: :learned)
      projected = described_class.mind.projection(identity: person, **input)
      expect(projected[:task]).to eq('release_review')
      issuer = { advisory_id: offer.fetch(:advisory_id), identity: person }
      expect(described_class.advisory_current?(**issuer, **input)).to be(true)
      expect(described_class.record_response_applied(**issuer, applied: receipt(offer:))).to include(recorded: true)
      expect(report[:observations]).to eq(2)
    end

    it 'keeps a late check out of a duplicate and refuses the offer after a correction' do
      offer = prepare_reply(text: question)
      issuer = { advisory_id: offer[:advisory_id], identity: person }
      expect(jobs.first.call).to include(success: true)
      expect(directives(id: 'one', thread: 'one')).to eq([check])
      retry_offer = described_class.advise(caller: caller_info, same_turn: true, **input)
      expect(Legion::JSON.dump(retry_offer)).not_to include(check)
      allow(Legion::LLM).to receive(:started?).and_return(false)
      submit(text: 'I prefer short answers.', id: 'changed')
      expect(described_class.advisory_current?(**issuer, **input)).to be(false)
      result = described_class.record_response_applied(**issuer, applied: receipt(offer:))
      expect(result).to include(recorded: false, reason: :correlation_mismatch)
    end
  end

  it 'records a terminal provider miss once and retains the literal instruction after reboot' do
    allow(Legion::LLM).to receive(:chat).and_raise(Legion::LLM::Errors::NoLaneAvailable)
    text = 'I prefer short answers.'
    expect(observe(text: text)).to include(observed: true, interpretation_status: :queued)
    expect(jobs.first.call).to include(success: false, status: :failed)
    expect(jobs.first.call).to include(success: false, status: :stale)
    restart
    expect(observe(text: text)).to include(observed: false, reason: :duplicate)
    expect(report).to include(observations: 1, preferences: { 'verbosity' => 'concise' }, concepts: [])
    expect(report[:understanding]).to include(status: 'offline', reason: 'provider_error', fallback: 1, interpreted: 0)
    expect(jobs.size).to eq(1)
    expect(Legion::LLM).to have_received(:chat).once
  end

  it 'distinguishes an unusable first answer from a provider timeout' do
    allow(Legion::LLM).to receive(:chat).and_return(narration(text: Legion::JSON.dump(valid: false, data: proposal)))
    observe
    expect(jobs.first.call).to include(success: false, status: :failed)
    expect(report[:understanding]).to include(status: 'offline', reason: 'invalid_output')
    expect(report[:concepts]).to be_empty
    expect(report.dig(:activity, :dream, :reason)).to eq(:no_signal)
  end

  it 'uses the original contact time when deferred learning confirms the first evidence before Tick' do
    now = Time.now.utc
    allow(Time).to receive(:now) { now }
    allow(Legion::LLM).to receive(:chat).and_return(narration(text: Legion::JSON.dump(proposal.merge(preferences: []))))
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
      expect(Legion::LLM).to have_received(:chat).twice
    end
  end

  it 'keeps the most recent status when an older conversation fails later' do
    observe(id: 'first')
    observe(id: 'second')
    empty = proposal.merge(preferences: [], concepts: [])
    allow(Legion::LLM).to receive(:chat).and_return(narration(text: Legion::JSON.dump(empty)))
    expect(jobs.last.call).to include(success: true)
    allow(Legion::LLM).to receive(:chat).and_raise(Timeout::Error)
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
    allow(Legion::LLM).to receive(:chat) do
      expect(described_class.erase_private_mind!(identity: person)).to include(erased: true)
      raise Timeout::Error
    end
    expect(jobs.first.call).to include(success: false, status: :stale)
    expect(report[:available]).to be(false)
  end
end
