# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'idle learning checks' do
  include_context 'a verified GAIA partnership'

  let(:scope) { { identity: person, conversation_id: 'thread', exchange_id: 'turn' } }
  let(:signals) { [scope.merge(source_type: :human_direct)] }
  let(:host) { Struct.new(:idle_clock).new(nil) }

  it 'does not resolve a mind or check policy when the tick has nothing to learn' do
    allow(described_class).to receive(:mind).and_call_original
    allow(described_class).to receive(:private_capability?).and_call_original
    described_class.send(:learn_tick, { results: {} }, scope, [], host: host)
    described_class.send(:learn_tick, { results: {} }, scope.except(:identity), signals, host: host)
    described_class.send(:learn_tick, {}, scope, signals, host: host)
    expect(described_class).not_to have_received(:mind)
    expect(described_class).not_to have_received(:private_capability?)
  end

  it 'keeps the learning grant and exchange scope for a human tick even with an empty phase map' do
    active = described_class.mind
    result = { results: {} }
    RSpec::Mocks.with_temporary_scope do
      allow(described_class).to receive(:private_capability?).and_call_original
      allow(described_class).to receive(:private_capability?).with(capability: :learn).and_return(false)
      expect(active).not_to receive(:complete_tick)
      described_class.send(:learn_tick, result, scope, signals, host: host)
      expect(result).not_to have_key(:individuality)
    end
    expect(active).to receive(:complete_tick).with(**scope, signals: signals, results: {}, idle_clock: nil)
                                             .and_return(recorded: true)
    described_class.send(:learn_tick, result, scope, signals, host: host)
    expect(result[:individuality]).to eq(recorded: true)
  end

  it 'does not check policy again for a completed local scan' do
    described_class.heartbeat
    expect(described_class.mind.measurement_scan_due?).to be(false)
    allow(described_class).to receive(:mind).and_call_original
    allow(described_class).to receive(:private_capability?).and_call_original
    described_class.send(:recover_measurement)
    expect(described_class).not_to have_received(:mind)
    expect(described_class).not_to have_received(:private_capability?)
  end

  it 'does not consume a due wake after shutdown begins or the authorized mind changes' do
    active = described_class.mind
    RSpec::Mocks.with_temporary_scope do
      allow(active).to receive(:measurement_scan_due?).and_return(true)
      allow(described_class).to receive(:started?).and_return(false, true)
      expect(described_class).to receive(:mind).once.and_return(Object.new)
      expect(active).not_to receive(:recover_measurement)
      2.times { described_class.send(:recover_measurement) }
    end
  end

  it 'preserves a newly due sample through a denied read and recovers it on the next idle heartbeat' do
    described_class.heartbeat
    active = described_class.mind
    expect(active.measurement_scan_due?).to be(false)
    expect(described_class.observe_turn(**scope, content: 'Check the delivery date.')).to include(observed: true)
    described_class.sensory_buffer.drain_scope
    RSpec::Mocks.with_temporary_scope do
      allow(described_class).to receive(:private_capability?).with(capability: :read).and_return(false)
      expect(active).not_to receive(:recover_measurement)
      described_class.send(:recover_measurement)
    end
    expect(active.measurement_scan_due?).to be(true)
    described_class.heartbeat
    store = Legion::Gaia::Mind::Store.new(database: db, agent_id: agent)
    state = store.read(identity: person)
    expect(state.dig(:self, :identity, :model, :vocabulary_patterns, :observations)).to eq(1)
    expect(state[:observations]).to eq(1)
  end
end
