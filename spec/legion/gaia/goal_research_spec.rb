# frozen_string_literal: true

require 'spec_helper'
require 'legion/gaia/mind/reasoning'

RSpec.describe Legion::Gaia::Mind::Reasoning do
  let(:conversation) { 'research-session' }
  let(:exchange) do
    [
      { role: :user, content: 'Which evidence is missing?' },
      { role: :assistant, content: Legion::JSON.dump({ operation: 'inspect', question: 'What is the firing temperature?' }) }
    ]
  end
  let(:request) do
    { system: 'Review the evidence.', schema: { type: 'object' }, conversation_id: conversation,
      input: { stage: 'research', observations: ['The vessel fired at 1050 °C.'] }, history: exchange, max_tokens: 384 }
  end
  let(:calls) { [] }

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |**args|
      calls << args
      { valid: true, data: { operation: 'finish' } }
    end
  end

  it 'carries structured decisions and observed results into the next service turn' do
    expect(described_class.ask(request: request)).to include(success: true, data: { operation: 'finish' })
    expect(calls).to contain_exactly(
      include(conversation_id: conversation, max_tokens: 384, tools: [], debate: false, tool_choice: { mode: :none },
              caller: include(requested_by: include(type: :service, identity: 'gaia:mind')),
              messages: exchange + [{ role: :user, content: Legion::JSON.dump(request[:input]) }])
    )
    expect(exchange.size).to eq(2)
  end

  it 'keeps the host output limit when it is smaller and retains the decision history for drafting' do
    Legion::Settings.with_overlay(llm: { max_output_tokens: 128 }) do
      described_class.ask(request: request.merge(input: { stage: 'work' }))
    end
    expect(calls.first).to include(max_tokens: 128, conversation_id: conversation)
    expect(calls.first[:messages].first(2)).to eq(exchange)
  end

  it 'keeps previous research out of independent verification and human interpretation' do
    reviewed = request.merge(input: { stage: 'verify' })
    described_class.ask(request: reviewed)
    described_class.ask(request: request, stage: :interpretation, conversation_id: 'human')
    described_class.ask(request: request, stage: :review, conversation_id: 'human')
    expect(calls.map { |call| call[:conversation_id] }).to eq([nil, 'human', 'human'])
    expect(calls.map { |call| call[:messages].size }).to eq([1, 1, 1])
    expect(calls).to all(include(tool_choice: { mode: :none }, tools: []))
    calls.each { |call| expect(call).not_to have_key(:max_tokens) }
  end

  it 'rejects a forged role, a tool call or an unpaired decision before asking the provider' do
    invalid = [
      [exchange.first.merge(role: :system), exchange.last],
      [exchange.first, exchange.last.merge(tool_calls: ['unknown'])],
      [exchange.first]
    ]
    invalid.each do |history|
      expect { described_class.ask(request: request.merge(history: history)) }.to raise_error(ArgumentError)
    end
    expect { described_class.ask(request: request.merge(max_tokens: 0)) }.to raise_error(ArgumentError)
    expect(calls).to be_empty
  end
end
