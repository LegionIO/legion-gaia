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
  let(:chat_calls) { [] }

  def chat_response(data: nil, content: nil)
    Legion::LLM::Inference::Response.build(
      request_id: 'chat-request', conversation_id: 'chat-conversation',
      message: { role: :assistant, content: content || Legion::JSON.dump(data) },
      routing: { provider: :fixture, instance: 'ordinary', model: 'chat' }, tokens: {}, stop: { reason: :end_turn }
    )
  end

  def chat_schema
    { type: 'object', properties: { operation: { type: 'string' } }, required: ['operation'],
      additionalProperties: false }
  end

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |**args|
      calls << args
      { valid: true, data: { operation: 'finish' } }
    end
    allow(Legion::LLM).to receive(:chat) do |**args|
      chat_calls << args
      chat_response(data: { operation: 'finish' })
    end
  end

  it 'carries structured decisions and observed results into the next service turn' do
    expect(described_class.ask(request: request)).to include(success: true, data: { operation: 'finish' })
    expect(calls).to contain_exactly(
      include(conversation_id: conversation, max_tokens: 384, debate: false,
              thinking: { enabled: false }, include_metadata: true,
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
    expect(calls.first).not_to have_key(:thinking)
    expect(calls.first[:messages].first(2)).to eq(exchange)
  end

  it 'keeps previous research out of independent verification and human interpretation' do
    reviewed = request.merge(input: { stage: 'verify' })
    described_class.ask(request: reviewed)
    described_class.ask(request: request.merge(schema: chat_schema), stage: :interpretation, conversation_id: 'human')
    described_class.ask(request: request.merge(schema: chat_schema), stage: :review, conversation_id: 'human')
    expect(calls.map { |call| call[:conversation_id] }).to eq([nil])
    expect(calls.map { |call| call[:messages].size }).to eq([1])
    expect(chat_calls.map { |call| call[:conversation_id] }).to eq(%w[human human])
    expect(chat_calls.map { |call| call[:messages].size }).to eq([1, 1])
    (calls + chat_calls).each do |call|
      expect(call).not_to have_key(:tool_choice)
      expect(call).not_to have_key(:tools)
      expect(call).not_to have_key(:max_tokens)
    end
  end

  it 'limits the conversation thinking budget to the two human service stages' do
    policy = { learning: { conversation_thinking: true, conversation_thinking_budget: 333 } }
    Legion::Settings.with_overlay(gaia: policy) do
      %i[interpretation review].each do |stage|
        described_class.ask(request: request.merge(schema: chat_schema), stage:, conversation_id: 'human')
      end
      described_class.ask(request:)
      %w[plan work verify].each { |stage| described_class.ask(request: request.merge(input: { stage: })) }
    end
    expect(chat_calls).to all(include(thinking: { enabled: true, budget: 333 }))
    chat_calls.each { |call| expect(call).not_to have_key(:max_tokens) }
    expect(calls.first).to include(thinking: { enabled: false }, max_tokens: 384)
    calls.last(3).each { |call| expect(call).not_to have_key(:thinking) }
  end

  it 'uses ordinary chat for typed human stages and locally refuses malformed or out-of-contract text' do
    typed = request.merge(schema: chat_schema, input: { human: 'Use concise replies.', prior: [] })
    expect(described_class.ask(request: typed, stage: :interpretation, conversation_id: 'human'))
      .to include(success: true, data: { operation: 'finish' })
    call = chat_calls.last
    expect(call).to include(debate: false,
                            thinking: { enabled: Legion::Settings[:gaia][:learning][:conversation_thinking] })
    expect(call).not_to have_key(:schema)
    expect(call).not_to have_key(:response_format)
    expect(call).not_to have_key(:tools)
    expect(call).not_to have_key(:tool_choice)
    expect(call).not_to have_key(:max_tokens)
    expect(call.fetch(:system)).to include(Legion::JSON.dump(chat_schema), 'Return only one JSON object')

    allow(Legion::LLM).to receive(:chat).and_return(
      chat_response(content: 'not json'), chat_response(data: { operation: 1 }),
      chat_response(data: { operation: 'finish', extra: true })
    )
    3.times do
      expect(described_class.ask(request: typed, stage: :interpretation, conversation_id: 'human'))
        .to eq(success: false, reason: :invalid_output)
    end
  end

  it 'strictly validates the existing closed review ballot over ordinary chat' do
    review_schema = {
      type: 'object', properties: {
        checks: { type: 'array', minItems: 1, maxItems: 1, items: {
          type: 'object', required: %w[ref supported], properties: {
            ref: { type: 'string', enum: ['c1'] }, supported: { type: 'boolean' }
          }, additionalProperties: false
        } }
      }, required: ['checks'], additionalProperties: false
    }
    review = request.merge(schema: review_schema, input: { candidates: [{ ref: 'c1' }] })
    allow(Legion::LLM).to receive(:chat).and_return(chat_response(data: { checks: [{ ref: 'c1', supported: true }] }))
    expect(described_class.ask(request: review, stage: :review, conversation_id: 'human'))
      .to include(success: true, data: { checks: [{ ref: 'c1', supported: true }] })

    allow(Legion::LLM).to receive(:chat).and_return(chat_response(data: { checks: [{ ref: 'c1', supported: 'yes' }] }))
    expect(described_class.ask(request: review, stage: :review, conversation_id: 'human'))
      .to eq(success: false, reason: :invalid_output)
  end

  %w[plan verify].each do |phase|
    it "accepts a fresh #{phase} lookup and excludes earlier exchanges from another phase" do
      prompt = { role: :user, content: Legion::JSON.dump({ stage: 'research', phase: phase }) }
      query = request.merge(conversation_id: 'b' * 64, history: [prompt, exchange.last],
                            input: { stage: phase, observation: { sources: [{ id: 92, content: 'Kiln log' }] } })
      expect(described_class.ask(request: query)).to include(success: true)
      expect(calls.first).to include(conversation_id: 'b' * 64, debate: false)
      expect(calls.first).not_to have_key(:thinking)
      expect(calls.first[:messages]).to eq(query[:history] + [{ role: :user,
                                                                content: Legion::JSON.dump(query[:input]) }])

      earlier = prompt.merge(content: Legion::JSON.dump({ stage: 'research', phase: 'work' }))
      [nil, [], [earlier, exchange.last]].each do |history|
        expect { described_class.ask(request: query.merge(history: history)) }.to raise_error(ArgumentError)
      end
      expect { described_class.ask(request: query, conversation_id: 'c' * 64) }.to raise_error(ArgumentError)
      expect(calls.length).to eq(1)
    end
  end

  context 'with measured structured output' do
    let(:messages) { [] }
    let(:usage) do
      {
        request_id: 'r-5', conversation_id: 'service-3', stop: { reason: :max_tokens },
        tokens: { input: 2095, output: 384, thinking: 374, total: 2479 },
        routing: { provider: :fixture, instance: 'preferred', model: 'reasoning' }
      }
    end

    before do
      allow(described_class.log).to receive(:unknown) do |message = nil, **fields, &block|
        messages << [message || block.call, fields]
      end
    end

    it 'pairs each call with its terminal event and keeps a truncated selection invalid' do
      expect(Legion::LLM).to receive(:structured) do |thinking:, max_tokens:, include_metadata:, **|
        expect(messages.size).to eq(1)
        expect([thinking, max_tokens, include_metadata]).to eq([{ enabled: false }, 384, true])
        { valid: false, metadata: usage, data: { action: 'done', question: '' } }
      end
      selector = request.merge(input: { stage: 'research', phase: 'work', goal: {}, available: ['inventory'] })
      expect(described_class.ask(request: selector)).to eq(success: false, reason: :invalid_output)
      expect(messages.size).to eq(2)
      first, last = messages.map(&:first)
      call_id = first[/call_id=([a-f0-9]{24})/, 1]
      expect(call_id).not_to be_nil
      expect(first).to include('status=starting', 'purpose=select_tool', 'phase=work', 'thinking=false',
                               'max_tokens=384', 'history_messages=2', 'added=available')
      expect(last).to include("call_id=#{call_id}", 'success=false', 'status=invalid_output',
                              'stop_reason=max_tokens', 'input_tokens=2095', 'output_tokens=384',
                              'thinking_tokens=374', 'total_tokens=2479', 'service_request_id=r-5',
                              'provider=fixture', 'instance=preferred', 'model=reasoning', 'result=none',
                              'service_conversation_id=service-3')
      expect(last).not_to include('proposed_action')
      expect(last).not_to match(/\brequest_id=/)
      expect(messages.map(&:last)).to all(include(conv_id: conversation))
    end

    it 'reports the offered selector choice without claiming execution or including the private question' do
      answer = { action: 'inventory', question: 'What is left in storage?' }
      allow(Legion::LLM).to receive(:structured).and_return(valid: true, data: answer)
      selector = request.merge(input: { stage: 'research', phase: 'work', available: ['inventory'] })
      expect(described_class.ask(request: selector)).to include(success: true, data: answer)
      expect(messages.last.first).to include('proposed_action=inventory')
      expect(messages.last.first).not_to include(answer.fetch(:question))
      described_class.ask(request: request)
      expect(messages.last.first).to include('proposed_action=unavailable')
    end

    it 'reports added dialogue without inventing missing token usage' do
      dialogue = [{ role: 'user', content: 'What is next?' }]
      with_history = request.merge(schema: chat_schema,
                                   input: { human: 'Use concise replies.', prior: [], recent_turns: dialogue })
      described_class.ask(request: with_history, stage: :interpretation, conversation_id: 'c', exchange_id: 'e')
      expect(messages.first.first).to include('purpose=interpret_human_turn', 'added=recent_turns', 'recent_messages=1')
      expect(messages.last.first).to include('success=true', 'input_tokens=unreported', 'thinking_tokens=unreported')
      expect(messages.map(&:last)).to all(include(conv_id: 'c', exchange_id: 'e'))
    end

    it 'closes the same call on a provider timeout or a raised programming error' do
      allow(described_class).to receive(:handle_exception)
      allow(Legion::LLM).to receive(:structured).and_raise(Timeout::Error)
      expect(described_class.ask(request: request)).to include(reason: :timeout)
      expect(messages.last.first).to include('success=false', 'status=timeout')
      allow(Legion::LLM).to receive(:structured).and_raise(NoMethodError, 'implementation defect')
      expect { described_class.ask(request: request) }.to raise_error(NoMethodError)
      expect(messages.size).to eq(4)
      expect(messages.last.first).to include('success=false', 'status=raised')
    end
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
