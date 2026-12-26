# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Anticipation do
  let(:registry) { double('registry') }
  let(:alice_runner) { Legion::Gaia::RunnerHost.new(runner_module: Module.new, identity: 'alice') }
  let(:bob_runner) { Legion::Gaia::RunnerHost.new(runner_module: Module.new, identity: 'bob') }
  let(:prediction) do
    { prediction_id: 'p1', identity: 'alice', agent_id: 'instance-a', confidence: 0.8, status: :pending,
      description: 'private description', context: { conversation_id: 'c1', exchange_id: 'e1',
                                                     prediction_claim: { expected_outcome: true },
                                                     pre_stage_entries: [{ id: 'relevant', text: 'private' }] } }
  end

  before do
    Legion::Gaia::BondRegistry.reset!
    allow(Legion::Gaia).to receive(:agent_id).and_return('instance-a')
    allow(Legion::Gaia).to receive(:tick_result_for).and_return(nil)
    allow(Legion::Gaia).to receive(:registry).and_return(registry)
    allow(registry).to receive(:runner_instances_for).with(identity: 'alice')
                                                     .and_return(Prediction_Prediction: alice_runner)
    allow(registry).to receive(:runner_instances_for).with(identity: 'bob')
                                                     .and_return(Prediction_Prediction: bob_runner)
    [alice_runner, bob_runner].each do |runner|
      allow(runner).to receive(:supports_keyword?).and_return(true)
      allow(runner).to receive(:resolve_prediction).and_return(resolved: true)
    end
    allow(alice_runner).to receive(:pending_predictions).with(identity: 'alice', agent_id: 'instance-a')
                                                        .and_return(predictions: [prediction])
    allow(bob_runner).to receive(:pending_predictions).with(identity: 'bob', agent_id: 'instance-a')
                                                      .and_return(predictions: [])
    allow(alice_runner).to receive(:prediction)
      .with(prediction_id: 'p1', identity: 'alice', agent_id: 'instance-a')
      .and_return(found: true, prediction: prediction)
    allow(bob_runner).to receive(:prediction).and_return(found: false)
  end

  after { Legion::Gaia::BondRegistry.reset! }

  it 'reads the existing live human runner rather than constructing a new empty store' do
    result = described_class.build(identity: 'alice', context: { conversation_id: 'c1', rag_entry_count: 8 })
    expect(result).to include(prediction_id: 'p1', pre_staged: [{ id: 'relevant' }])
    expect(result.to_s).not_to include('private')
    expect(described_class.build(identity: 'bob', context: { conversation_id: 'c1' })).to be_nil
  end

  it 'allows a zero pre-staging budget while retaining the authorized prediction' do
    context = { conversation_id: 'c1', rag_entry_count: 8 }
    Legion::Settings.with_overlay(gaia: { anticipation: { max_prestaged: 0 } }) do
      expect(described_class.build(identity: 'alice', context: context)).to include(prediction_id: 'p1', pre_staged: [])
    end
    expect(described_class.build(identity: 'alice', context: context)[:pre_staged]).to eq([{ id: 'relevant' }])
  end

  it 'does not expose predictions from another human or conversation' do
    foreign = prediction.merge(prediction_id: 'private', identity: 'bob', confidence: 1.0)
    allow(alice_runner).to receive(:pending_predictions).and_return(predictions: [foreign, prediction])
    expect(described_class.build(identity: 'alice', context: { conversation_id: 'c1' })[:prediction_id]).to eq('p1')
    expect(described_class.build(identity: 'alice', context: { conversation_id: 'c2' })).to be_nil
  end

  it 'isolates different agent and project histories even when conversation IDs coincide' do
    other = prediction.merge(agent_id: 'instance-b', prediction_id: 'p2', confidence: 1.0)
    prediction[:context][:context_key] = 'a' * 64
    allow(alice_runner).to receive(:pending_predictions).and_return(predictions: [other, prediction])
    context = { conversation_id: 'c1', context_key: 'a' * 64 }
    expect(described_class.build(identity: 'alice', context: context)[:prediction_id]).to eq('p1')
    expect(described_class.build(identity: 'alice', context: context.merge(context_key: 'b' * 64))).to be_nil
    expect(described_class.build(identity: 'alice', context: context.except(:context_key))).to be_nil
    expect(alice_runner).not_to receive(:resolve_prediction)
    result = described_class.resolve(identity: 'alice', prediction_id: 'p1', actual: true, conversation_id: 'c1')
    expect(result).to include(resolved: false, reason: :not_found)
  end

  it 'does not read pending state from a legacy global provider' do
    allow(alice_runner).to receive(:supports_keyword?).and_return(false)
    expect(alice_runner).not_to receive(:pending_predictions)
    expect(described_class.build(identity: 'alice', context: { conversation_id: 'c1' })).to be_nil
  end

  it 'never exceeds a quarter of the existing context even for small context sizes' do
    prediction[:context][:pre_stage_entries] = 20.times.map { |index| { id: index } }
    result = described_class.build(identity: 'alice', context: { conversation_id: 'c1', rag_entry_count: 3 })
    expect(result[:pre_staged]).to eq([])
    result = described_class.build(identity: 'alice', context: { conversation_id: 'c1', rag_entry_count: 8 })
    expect(result[:pre_staged]).to eq([{ id: 0 }, { id: 1 }])
  end

  it 'resolves only a still-pending prediction for the matched human and conversation' do
    expect(alice_runner).to receive(:resolve_prediction).with(prediction_id: 'p1', outcome: :correct,
                                                              actual: true, identity: 'alice', agent_id: 'instance-a')
                                                        .and_return(resolved: true, outcome: :correct)
    described_class.resolve(identity: 'alice', prediction_id: 'p1', actual: true, conversation_id: 'c1')
    expect(bob_runner).not_to receive(:resolve_prediction)
    expect(described_class.resolve(identity: 'bob', prediction_id: 'p1', actual: 'yes', conversation_id: 'c1'))
      .to include(resolved: false, reason: :not_found)
    expect(described_class.resolve(identity: 'alice', prediction_id: 'p1', actual: 'yes', conversation_id: 'c2'))
      .to include(resolved: false, reason: :not_found)
    prediction[:status] = :resolved
    expect(described_class.resolve(identity: 'alice', prediction_id: 'p1', actual: 'yes', conversation_id: 'c1'))
      .to include(resolved: false, reason: :already_resolved)
  end

  it 'does not score a heuristic when the next message happens to match its text' do
    prediction[:context].delete(:prediction_claim)
    expect(alice_runner).not_to receive(:resolve_prediction)
    result = described_class.resolve(identity: 'alice', prediction_id: 'p1', actual: prediction[:description],
                                     conversation_id: 'c1')
    expect(result).to include(resolved: false, reason: :ungraded)
  end

  it 'leaves missing prediction attribution ungraded instead of recording an incorrect outcome' do
    allow(alice_runner).to receive(:prediction).and_return(found: false)
    expect(alice_runner).not_to receive(:resolve_prediction)
    expect(described_class.resolve(identity: 'alice', prediction_id: 'missing', actual: 'hello'))
      .to include(resolved: false, reason: :not_found)
  end

  it 'does not grade a stale prediction on a miss or an empty hit' do
    allow(alice_runner).to receive(:prediction).and_return({ found: false, prediction: prediction }, { found: true })
    expect(alice_runner).not_to receive(:resolve_prediction)
    2.times do
      expect(described_class.resolve(identity: 'alice', prediction_id: 'p1', actual: 'yes', conversation_id: 'c1'))
        .to include(resolved: false, reason: :not_found)
    end
  end

  it 'defers negative anticipations using this humans live empathy state' do
    prediction[:emotional_context] = { valence: -0.6 }
    empathy = double('live empathy', perspective_take: { model: { emotional_state: :stressed } })
    allow(registry).to receive(:runner_instances_for).with(identity: 'alice').and_return(
      Prediction_Prediction: alice_runner, Social_TheoryOfMind: empathy
    )
    expect(described_class.build(identity: 'alice', context: { conversation_id: 'c1' })).to be_nil
    allow(empathy).to receive(:perspective_take).and_return(model: { emotional_state: :calm })
    expect(described_class.build(identity: 'alice', context: { conversation_id: 'c1' })[:prediction_id]).to eq('p1')
  end

  it 'fails closed on a failed scoped entropy check without consulting a global fingerprint' do
    allow(Legion::Gaia).to receive(:tick_result_for)
      .with(identity: 'alice', conversation_id: 'c1', context_key: nil)
      .and_return(results: { identity_entropy_check: { status: :failed } })
    expect(alice_runner).not_to receive(:resolve_prediction)
    expect(described_class.resolve(identity: 'alice', prediction_id: 'p1', actual: 'deploy', conversation_id: 'c1'))
      .to include(resolved: false, reason: :high_entropy)
  end

  it 'keeps unregistered and anonymous calls unpersonalized' do
    expect(described_class.build(identity: nil, context: {})).to be_nil
    allow(registry).to receive(:runner_instances_for).with(identity: 'alice').and_return({})
    expect(described_class.build(identity: 'alice', context: {})).to be_nil
    expect(described_class.resolve(identity: 'alice', prediction_id: 'p1', actual: 'deploy')).to be_nil
  end
end
