# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind::Reasoning, 'turn accounting' do
  include_context 'a verified GAIA partnership'

  let(:events) { [] }
  let(:content) { 'What day is tomorrow?' }
  let(:empty) do
    { domain: 'general', topic: '', cues: [], relevant_ids: [], preferences: [], signals: [], concepts: [],
      direction: { check: '', countercheck: '', evidence: '', ref: '' } }
  end
  let(:metadata) do
    { stop: { reason: :end_turn }, output_limit: { requested_max_tokens: 32_768, effective_max_tokens: 4096 },
      tokens: { input: 240, output: 52, thinking: 8, cache_read: 120, cache_write: 0, total: 292 } }
  end

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(described_class.log).to receive(:unknown) { |message = nil, **, &block| events << (message || block.call) }
  end

  def observe(understand: true, **options)
    learning = { understand_conversations: understand, wait_for_interpretation: true, **options }
    Legion::Settings.with_overlay(gaia: { learning: learning }) do
      Legion::Gaia.observe_turn(identity: person, content:, conversation_id: 'dialogue', exchange_id: 'question',
                                event_key: Digest::SHA256.hexdigest('synthetic turn'))
    end
  end

  def owner_receipt(result:)
    receipt = Legion::Gaia::Routes.ingest_receipt(result:, frame_id: 'question')
    Legion::Gaia::Routes.ingest_data(receipt:, local_result: result)
  end

  def chat_reply(data: nil, content: nil, stop: :end_turn, tokens: {}, routing: {})
    Legion::LLM::Inference::Response.build(
      request_id: 'service-request', conversation_id: 'service-conversation',
      message: { role: :assistant, content: content || Legion::JSON.dump(data) },
      stop: { reason: stop }, tokens:, routing:
    )
  end

  it 'does not enable thinking just because a budget is configured' do
    expect(Legion::LLM).to receive(:chat).once do |thinking:, **|
      expect(thinking).to eq(enabled: false)
      chat_reply(data: empty)
    end
    expect(observe(conversation_thinking: false, conversation_thinking_budget: 1024)).to include(interpreted: true)
    expect(events.first).to include('thinking=false', 'requested_thinking_budget=unset')
  end

  it 'leaves the provider budget unset unless the operator supplies one' do
    expect(Legion::Settings[:gaia][:learning][:conversation_thinking_budget]).to be_nil
    expect(Legion::LLM).to receive(:chat).once do |thinking:, **|
      expect(thinking).to eq(enabled: true)
      chat_reply(data: empty)
    end
    expect(observe(conversation_thinking: true)).to include(interpreted: true)
    expect(events.first).to include('thinking=true', 'requested_thinking_budget=unset')
  end

  it 'separates the host setting, the last submission, its returned bytes and its measured cache counters' do
    raw = Legion::JSON.dump(empty)
    expect(Legion::LLM).to receive(:chat).once.and_return(chat_reply(data: empty, tokens: metadata[:tokens]))
    result = observe
    expect(result).to include(observed: true, learned: false, interpreted: true, interpretation_status: :interpreted)
    expect(owner_receipt(result:)).to include(interpretation_status: :interpreted)
    expect(events.size).to eq(2)
    expect(events.first).to include("configured_max_output_tokens=#{Legion::Settings[:llm][:max_output_tokens]}")
    expect(events.last).to include('requested_max_tokens=unreported', 'effective_max_tokens=unreported',
                                   'cache_read_tokens=120',
                                   'cache_write_tokens=0', "output_bytes=#{raw.bytesize}", 'thinking_tokens=8',
                                   'output_tokens=52', 'stop_reason=end_turn')
    expect(events.join).not_to include(content)
    expect(events.join).not_to include(raw)
  end

  it 'keeps absent limits and counters distinct from a reported zero on a truncated interpretation' do
    expect(Legion::LLM).to receive(:chat).once.and_return(chat_reply(content: '{', stop: :max_tokens))
    result = observe
    expect(result).to include(observed: true, interpreted: false, interpretation_status: :offline)
    expect(owner_receipt(result:)).to include(interpretation_status: :offline)
    expect(events.last).to include('stop_reason=max_tokens', 'requested_max_tokens=unreported',
                                   'effective_max_tokens=unreported', 'cache_read_tokens=unreported',
                                   'cache_write_tokens=unreported', 'output_bytes=1')
  end

  context 'when the independent review fails' do
    let(:content) { 'I prefer short answers.' }

    it 'distinguishes partial interpretation from a completed review' do
      preference = { domain: 'verbosity', value: 'concise', task: '', operation: 'set', scope: 'standing',
                     evidence: content }
      reading = empty.merge(preferences: [preference])
      expect(Legion::LLM).to receive(:chat).twice.and_return(
        chat_reply(data: reading), chat_reply(content: '{')
      )
      result = observe
      expect(result).to include(observed: true, interpreted: false, interpretation_status: :partial)
      expect(owner_receipt(result:)).to include(interpretation_status: :partial)
    end
  end

  context 'with a thinking budget and a truncated service reply' do
    let(:content) { 'Prefiero respuestas breves.' }

    %i[interpretation review].each do |stage|
      it "reports an interrupted #{stage} once and gives no preference credit" do
        preferences = [{ domain: 'verbosity', value: 'concise', task: '', operation: 'set',
                         scope: 'standing', evidence: content }]
        expected_calls = stage == :review ? 2 : 1
        expect(Legion::LLM).to receive(:chat).exactly(expected_calls).times do |messages:, thinking:, **options|
          expect(thinking).to eq(enabled: true, budget: 1024)
          expect(options).not_to have_key(:max_tokens)
          input = Legion::JSON.load(messages.last[:content])
          if stage == :review && !input[:candidates]
            chat_reply(data: empty.merge(preferences:))
          else
            chat_reply(content: '{', stop: :max_tokens, tokens: { thinking: 1000 })
          end
        end
        result = observe(conversation_thinking: true, conversation_thinking_budget: 1024)
        expect(result).to include(observed: true, learned: false, interpreted: false, evidence_changes: [],
                                  interpretation_status: stage == :review ? :partial : :offline)
        expect(report[:preferences]).to be_empty
        expect(events.size).to eq(expected_calls * 2)
        expect(events.last(2).first).to include("operation=#{stage}", 'requested_thinking_budget=1024')
        expect(events.last).to include('status=invalid_output', 'success=false', 'stop_reason=max_tokens',
                                       'thinking_tokens=1000')
      end
    end
  end

  it 'reports disabled interpretation without claiming an attempted model call' do
    expect(Legion::LLM).not_to receive(:chat)
    result = observe(understand: false)
    expect(result).to include(interpreted: false, interpretation_status: :disabled)
    expect(owner_receipt(result:)).to include(interpretation_status: :disabled)
    expect(events).to be_empty
  end
end
