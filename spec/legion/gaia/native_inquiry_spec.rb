# frozen_string_literal: true

require 'spec_helper'
require 'legion/gaia/mind/native_inquiry'

RSpec.describe Legion::Gaia::Mind::NativeInquiry do
  include_context 'a migrated GAIA database'

  let(:identity) { 'reader' }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: 'agent-a') }
  let(:mind) { Legion::Gaia::Mind.new(store: store) }
  let(:selected) do
    { seed: 'The observed reset is uncertain.', seed_revision: store.digest(parts: %w[seed revision]),
      seed_origins: [], source_trace_ids: [], participants: %w[first second] }
  end
  let(:context) { { dream: { conversation: selected } } }
  let(:task) { { identity: identity, context_key: 'global' } }
  let(:native) do
    { success: true, status: :completed, fleet: false, continue: false, run_id: 'run-1', turns: 1,
      transcript: [{ index: 0, producer: 'first', content: 'What changed in the reset?', usage: {} }],
      dispatches: [{ turn: 1, seat: 'first', request_id: 'request-1' }] }
  end
  let(:plexus) do
    module_with_runner = Module.new
    module_with_runner.define_singleton_method(:settings) { { enabled: true } }
    runner = Module.new
    runner.const_set(:Converse, Module.new)
    module_with_runner.const_set(:Runners, runner)
    module_with_runner
  end
  let(:receiver) do
    active_context = context
    active_mind = mind
    Object.new.extend(described_class).tap do |owner|
      owner.instance_variable_set(:@mind_store, store)
      owner.define_singleton_method(:current_dream_context) { |**| active_context }
      owner.define_singleton_method(:with_mind) { |_identity, _fallback, _capability, &block| block.call(active_mind) }
    end
  end

  before do
    expect(mind.observe(identity: identity, conversation_id: 'thread', exchange_id: 'one',
                        content: 'hello')).to include(recorded: true)
    stub_const('Legion::Extensions::Llm::Plexus', plexus)
  end

  it 'records one attempt before a completed native call and passes the exact final question to the owner' do
    expect(plexus::Runners::Converse).to receive(:converse).once.and_return(native)
    expect(mind).to receive(:retain_inquiry_result).once.with(
      identity: identity, context_key: 'global', generation: store.partner_scope(identity: identity),
      result: native, question: 'What changed in the reset?', turn: 1,
      seed: selected[:seed], seed_origins: [], source_trace_ids: []
    ).and_return(recorded: true, retained: true)

    expect(receiver.send(:run_native_inquiry, task: task, context: context,
                                              operation_id: 'operation-1')).to include(retained: true)
    event = ['inquiry_attempt', 'global', store.partner_scope(identity: identity), selected[:seed_revision]]
    expect(store.observed?(identity: identity, event: event)).to be(true)
    expect(receiver.send(:run_native_inquiry, task: task, context: context, operation_id: 'operation-2')).to be_nil
  end

  it 'does not retain a late native result or repeat its paid attempt' do
    current = context
    receiver.define_singleton_method(:current_dream_context) { |**| current }
    expect(plexus::Runners::Converse).to receive(:converse).once do
      current = nil
      native
    end
    expect(mind).not_to receive(:retain_inquiry_result)
    expect(receiver.send(:run_native_inquiry, task: task, context: context, operation_id: 'operation-1')).to be_nil
    event = ['inquiry_attempt', 'global', store.partner_scope(identity: identity), selected[:seed_revision]]
    expect(store.observed?(identity: identity, event: event)).to be(true)
    expect(receiver.send(:run_native_inquiry, task: task, context: context, operation_id: 'operation-2')).to be_nil
  end

  it 'does not attribute a question already present in the seed to a participant' do
    selected[:seed] = 'What changed in the reset?'
    selected[:seed_revision] = store.digest(parts: [selected[:seed], 'source-revision'])
    expect(plexus::Runners::Converse).to receive(:converse).once.and_return(native)
    expect(mind).not_to receive(:retain_inquiry_result)
    expect(receiver.send(:run_native_inquiry, task: task, context: context, operation_id: 'operation-1')).to be_nil
  end
end
