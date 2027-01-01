# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::PhaseWiring do
  let(:wonder) do
    { wonder_id: '6b043c86-ad2a-4124-9776-d7025537ab18', question: 'What makes this reset?', score: 0.62,
      domain: :mechanisms, source_trace_ids: ['trace-17'] }
  end
  let(:prior) { { working_memory_integration: { top_wonders: [wonder], active_count: 1 } } }
  let(:source) do
    { kind: 'wonder', wonder_id: wonder[:wonder_id], domain: 'mechanisms', source_trace_ids: ['trace-17'] }
  end

  it 'keeps the actual WMI source and canonical domain through a cold JSON round trip' do
    state = described_class.build_cognitive_state(prior_results: prior)
    expect(state[:curiosity]).to include(top_question: wonder[:question], top_domain: :mechanisms, source: source)
    restored = Legion::JSON.load(Legion::JSON.dump(state))
    expect(restored.dig(:curiosity, :source)).to eq(source)
    expect(prior.dig(:working_memory_integration, :top_wonders)).to eq([wonder])
  end

  it 'keeps legacy text without inventing source fields and withholds invalid attribution' do
    [wonder.except(:domain), wonder.except(:source_trace_ids), wonder.merge(score: Float::NAN),
     wonder.merge(source_trace_ids: %w[trace-17 trace-17])].each do |row|
      results = { working_memory_integration: { top_wonders: [row] } }
      state = described_class.build_cognitive_state(prior_results: results)
      expect(state.dig(:curiosity, :top_question)).to eq(wonder[:question])
      expect(state[:curiosity]).not_to have_key(:source)
    end
  end

  it 'clears wonder attribution when a signal replaces the winning content' do
    signal = { value: 'What opens the valve?', domain: :pressure, attention_score: 0.9 }
    state = described_class.build_cognitive_state(prior_results: prior, signals: [signal])
    expect(state[:curiosity]).to include(top_question: signal[:value], top_domain: :pressure)
    expect(state[:curiosity]).not_to have_key(:source)
    expect(state.dig(:emotion, :arousal)).to eq(0.9)
  end

  it 'clears wonder attribution and uses the screened selected trace domain when memory wins' do
    trace = { trace_id: 'other', domain_tags: ['pressure'], content_payload: { content: 'What opens the valve?' } }
    results = prior.merge(global_workspace: { broadcast: { content: { trace: trace } } })
    state = described_class.build_cognitive_state(prior_results: results)
    expect(state[:curiosity]).to include(top_question: 'What opens the valve?', top_domain: 'pressure')
    expect(state[:curiosity]).not_to have_key(:source)
    expect(wonder[:source_trace_ids]).to eq(['trace-17'])
  end

  it 'keeps broader local sources while withholding structurally incompatible Executive attribution' do
    [wonder.merge(source_trace_ids: Array.new(65) { |index| "trace-#{index}" }),
     wonder.merge(source_trace_ids: ['x' * 129]), wonder.merge(wonder_id: 'local-wonder')].each do |row|
      results = { working_memory_integration: { top_wonders: [row] } }
      local = described_class.build_cognitive_state(prior_results: results)
      expect(local.dig(:curiosity, :source, :wonder_id)).to eq(row[:wonder_id])
      outgoing = described_class::PHASE_ARGS.fetch(:action_selection).call(prior_results: results)
      expect(outgoing.dig(:cognitive_state, :curiosity)).not_to have_key(:source)
      expect(outgoing[:include_sources]).to be(true)
    end
  end
end
