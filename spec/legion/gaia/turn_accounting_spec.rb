# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind::Reasoning, 'turn accounting' do
  include_context 'a verified GAIA partnership'

  let(:events) { [] }
  let(:content) { 'What day is tomorrow?' }
  let(:empty) do
    { domain: 'general', topic: '', cues: [], relevant_ids: [], preferences: [], signals: [], concepts: [] }
  end
  let(:metadata) do
    { stop: { reason: :end_turn }, output_limit: { requested_max_tokens: 32_768, effective_max_tokens: 4096 },
      tokens: { input: 240, output: 52, thinking: 8, cache_read: 120, cache_write: 0, total: 292 } }
  end

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(described_class.log).to receive(:unknown) { |message = nil, **, &block| events << (message || block.call) }
  end

  def observe(understand: true)
    Legion::Settings.with_overlay(gaia: { learning: { understand_conversations: understand,
                                                      wait_for_interpretation: true } }) do
      Legion::Gaia.observe_turn(identity: person, content:, conversation_id: 'dialogue', exchange_id: 'question',
                                event_key: Digest::SHA256.hexdigest('synthetic turn'))
    end
  end

  it 'separates the host setting, the last submission, its returned bytes and its measured cache counters' do
    raw = Legion::JSON.dump(empty)
    expect(Legion::LLM).to receive(:structured).once.and_return(valid: true, data: empty, raw:, metadata:)
    expect(observe).to include(observed: true, learned: false, interpreted: true, interpretation_status: :interpreted)
    expect(events.size).to eq(2)
    expect(events.first).to include("configured_max_output_tokens=#{Legion::Settings[:llm][:max_output_tokens]}")
    expect(events.last).to include('requested_max_tokens=32768', 'effective_max_tokens=4096', 'cache_read_tokens=120',
                                   'cache_write_tokens=0', "output_bytes=#{raw.bytesize}", 'thinking_tokens=8',
                                   'output_tokens=52', 'stop_reason=end_turn')
    expect(events.join).not_to include(content)
    expect(events.join).not_to include(raw)
  end

  it 'keeps absent limits and counters distinct from a reported zero on a truncated interpretation' do
    reply = { valid: false, metadata: { stop: { reason: :max_tokens } } }
    expect(Legion::LLM).to receive(:structured).once.and_return(reply)
    expect(observe).to include(observed: true, interpreted: false, interpretation_status: :offline)
    expect(events.last).to include('stop_reason=max_tokens', 'requested_max_tokens=unreported',
                                   'effective_max_tokens=unreported', 'cache_read_tokens=unreported',
                                   'cache_write_tokens=unreported', 'output_bytes=unreported')
  end

  context 'when the independent review fails' do
    let(:content) { 'I prefer short answers.' }

    it 'distinguishes partial interpretation from a completed review' do
      preference = { domain: 'verbosity', value: 'concise', task: '', operation: 'set', scope: 'standing',
                     evidence: content }
      expect(Legion::LLM).to receive(:structured).twice.and_return(
        { valid: true, data: empty.merge(preferences: [preference]) }, { valid: false }
      )
      expect(observe).to include(observed: true, interpreted: false, interpretation_status: :partial)
    end
  end

  it 'reports disabled interpretation without claiming an attempted model call' do
    expect(Legion::LLM).not_to receive(:structured)
    expect(observe(understand: false)).to include(interpreted: false, interpretation_status: :disabled)
    expect(events).to be_empty
  end
end
