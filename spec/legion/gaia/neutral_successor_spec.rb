# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'
require 'timeout'

RSpec.describe Legion::Gaia, 'a need confirmed after newer contacts' do
  include_context 'a verified GAIA partnership'

  let(:jobs) { {} }
  let(:during) { [] }
  let(:calls) { [] }
  let(:worker) { Legion::Extensions::Agentic::Learning::TurnJobs }
  let(:registry) { Legion::Gaia::BondRegistry }
  let(:original) do
    'For every release I need a comparison of the outgoing provider request against the previous request.'
  end
  let(:weather) { 'Is the weather clear now?' }
  let(:replacement) { 'For each production rollout I need only a summary of the latest outbound payload.' }
  let(:interruption) { 'When is the next train?' }
  let(:correction) { 'Correction, I now prefer short answers.' }
  let(:reading) do
    { domain: 'general', topic: '', cues: [], relevant_ids: [], preferences: [], signals: [], concepts: [] }
  end
  let(:claim) do
    { kind: 'need', action: 'assert', scope: 'standing', ref: '', cues: [], source: 'explicit', confidence: 0.99,
      topic: 'provider request', value: 'Comparison of previous and outgoing requests for every release',
      evidence: original }
  end

  before do
    allow(worker).to receive_messages(hosted?: true, available?: true)
    allow(worker).to receive(:submit) do |operation:, exchange_id:, **|
      jobs[exchange_id] = operation
      { success: true, status: :queued }
    end
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |messages:, **|
      input = Legion::JSON.load(messages.last.fetch(:content))
      calls << input[:human]
      during.shift&.call if input[:human] == original
      raise Timeout::Error if input[:human] == interruption

      { valid: true, data: proposal(input:) }
    end
  end

  def proposal(input:, **)
    return { checks: input[:candidates].map { |item| { ref: item[:ref], supported: true } } } if input[:candidates]

    case input[:human]
    when original
      reading.merge(domain: 'release_review', topic: claim[:topic], concepts: [claim])
    when replacement
      item = claim.merge(topic: 'production rollout', value: 'Only summarize the newest outbound payload',
                         evidence: replacement)
      reading.merge(topic: item[:topic], concepts: [item])
    when correction
      setting = { domain: 'verbosity', value: 'concise', operation: 'set', scope: 'standing', task: '',
                  evidence: correction }
      reading.merge(preferences: [setting])
    else reading
    end
  end

  def contact(id:, text: weather, room: 'release', **)
    described_class.observe_turn(identity: person, conversation_id: room, exchange_id: id,
                                 event_key: Digest::SHA256.hexdigest(id), content: text)
  end

  def enqueue(id:, **)
    expect(contact(id:, **)).to include(observed: true, interpretation_status: :queued)
    jobs.fetch(id)
  end

  def finish(id:, **)
    enqueue(id:, **).call(current: -> { true })
  end

  it 'keeps one original fact across neutral contacts in interleaved conversations and restart' do
    source = enqueue(id: 'first', text: original)
    during << lambda do
      %w[side release third release].each_with_index do |room, index|
        expect(finish(id: "next-#{index}", room:)).to include(success: true, status: :interpreted)
      end
    end
    expect(source.call(current: -> { true })).to include(success: true, status: :learned)
    expect(source.call(current: -> { true })).to include(success: false, status: :stale)
    expect(contact(id: 'first', text: original)).to include(observed: false, reason: :duplicate)
    expect(calls).to eq([original, weather, weather, weather, weather])
    restart
    expect(report).to include(observations: 5, preferences: {}, hypotheses: [],
                              understanding: include(interpreted: 5, fallback: 0, status: 'interpreted'))
    expect(report[:concepts]).to contain_exactly(include(kind: 'need', topic: claim[:topic], source: 'explicit'))
    expect(report[:concepts].first[:evidence_ids].size).to eq(1)
  end

  it 'distinguishes a historical failed reading from an incomplete successor' do
    expect(finish(id: 'past', text: interruption, room: 'earlier')).to include(status: :failed)
    during << -> { expect(finish(id: 'later')).to include(status: :interpreted) }
    expect(finish(id: 'first', text: original)).to include(status: :learned)
    expect(report[:understanding]).to include(interpreted: 2, fallback: 1)
  end

  it 'does not start a superseded interpretation' do
    source = enqueue(id: 'first', text: original)
    finish(id: 'later')
    expect(source.call(current: -> { true })).to include(status: :stale)
    expect(calls).to eq([weather])
  end

  it 'leaves an unresolved later job in control without waiting for it' do
    during << -> { enqueue(id: 'later', text: replacement) }
    expect(finish(id: 'first', text: original)).to include(status: :stale)
    expect(jobs.fetch('later').call(current: -> { true })).to include(status: :learned)
    expect(report[:concepts]).to contain_exactly(include(topic: 'production rollout'))
  end

  it 'keeps a newer competing need even when the reader used a different topic' do
    during << -> { expect(finish(id: 'later', text: replacement)).to include(status: :learned) }
    expect(finish(id: 'first', text: original)).to include(status: :stale)
    expect(report[:concepts]).to contain_exactly(include(topic: 'production rollout'))
  end

  it 'does not skip over a correction between two neutral turns' do
    during << lambda do
      finish(id: 'second')
      expect(contact(id: 'third', text: correction)).to include(interpretation_status: :interpreted)
      finish(id: 'fourth')
    end
    expect(finish(id: 'first', text: original)).to include(status: :stale)
    expect(report[:concepts]).to be_empty
    expect(report[:preferences]).to include('verbosity' => 'concise')
  end

  it 'requires the whole interval to be retained and complete' do
    during << lambda do
      expect(finish(id: 'lost', text: interruption)).to include(status: :failed)
      finish(id: 'later')
    end
    expect(finish(id: 'first', text: original)).to include(status: :stale)
    Legion::Settings.with_overlay(gaia: { tick: { signal_capacity: 1 } }) do
      during << -> { finish(id: 'newest') }
      expect(finish(id: 'second', text: original)).to include(status: :stale)
    end
    expect(report[:concepts]).to be_empty
  end

  it 'does not reconstruct a removed relationship from stored evidence' do
    during << lambda do
      finish(id: 'later')
      registry.erase_partner!(identity: person)
    end
    expect(finish(id: 'first', text: original)).to include(status: :stale)
    expect(registry.entry(identity: person, recover: false)).to be_nil
    expect(report[:concepts]).to be_empty
  end

  it 'discards a delayed claim when Memory cannot confirm it as a fact' do
    during << -> { finish(id: 'later') }
    policy = { agentic: { memory: { partner_knowledge: { direct_threshold: 1.0 } } } }
    Legion::Settings.with_overlay(extensions: policy) do
      expect(finish(id: 'first', text: original)).to include(status: :stale)
    end
    restart
    expect(report).to include(observations: 2, concepts: [], hypotheses: [], pursuits: [])
    expect(report.dig(:activity, :dream, :reason)).to eq(:no_signal)
  end

  it 'honors a cancelled learning job before committing its already staged need' do
    active = true
    during << -> { finish(id: 'later') }
    allow(described_class.mind).to receive(:record_interpretation!).and_wrap_original do |write, **args|
      result = write.call(**args)
      active = false if args[:mode] == :independent
      result
    end
    source = enqueue(id: 'first', text: original)
    expect(source.call(current: -> { active })).to include(status: :stale)
    expect(active).to be(false)
    restart
    expect(report).to include(observations: 2, concepts: [], understanding: include(interpreted: 1, fallback: 1))
  end

  it 'rolls back a change in authority even after staging the older fact' do
    registry.register(identity: person, bond: :partner, strength: 0.9)
    during << -> { finish(id: 'later') }
    allow(described_class.mind).to receive(:record_interpretation!).and_wrap_original do |write, **args|
      result = write.call(**args)
      if args[:mode] == :independent
        registry.erase_partner!(identity: person)
        registry.register(identity: person, bond: :colleague, strength: 0.9)
      end
      result
    end
    expect(finish(id: 'first', text: original)).to include(status: :stale)
    expect(registry.role(identity: person)).to eq(:colleague)
    restart
    expect(report).to include(observations: 2, concepts: [], understanding: include(interpreted: 1, fallback: 1))
  end
end
