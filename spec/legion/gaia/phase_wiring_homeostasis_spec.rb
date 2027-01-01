# frozen_string_literal: true

require 'legion/extensions/agentic/homeostasis/core/client'
require 'legion/extensions/tick/runners/orchestrator'

RSpec.describe Legion::Gaia::PhaseWiring do
  let(:regulator) { Legion::Extensions::Agentic::Homeostasis::Core::Client.new }
  let(:phase_state) { { signals: {} } }
  let(:handlers) do
    described_class.build_phase_handlers(runner_instances: { Homeostasis_Homeostasis: regulator },
                                         phase_state: phase_state)
  end
  let(:previous) { { memory_consolidation: { status: :deferred, reason: :background_decay_actor } } }
  let(:receipt) { { maintained_at: Time.now.utc, total: 10, pruned: 2 }.freeze }
  let(:boot) { { agent_id: 'agent-a', generation: Object.new.freeze }.freeze }

  before { allow(Legion::Gaia).to receive(:memory_snapshot_scope).and_return(boot) }

  it 'receives actual Tick budget and elapsed seconds in the full active schedule' do
    tick = Object.new.extend(Legion::Extensions::Tick::Runners::Orchestrator)
    result = tick.execute_tick(signals: [{ source_type: :human_direct }],
                               phase_handlers: handlers.slice(:homeostasis_regulation))
    expect(result.fetch(:budget)).to be_positive
    expect(result.dig(:results, :homeostasis_regulation, :signals, :cognitive_load)).to include(:type)
    measured = regulator.modulation_for(subsystem: :cognitive_load).dig(:setpoint, :current_value)
    expect(measured).to be_between(0.0, result[:elapsed] / result[:budget])
  end

  it 'keeps prior health separate from trust and uses only timing supplied by Tick' do
    prior = { elapsed: 999, budget: 1000, previous_cognitive_health: 1, prediction_engine: { confidence: 0.9 } }
    fields = described_class.homeostasis_inputs(context: { prior_results: prior, previous_reflection: { health: 0.2 } })
    expect(fields).to eq(previous_cognitive_health: 0.2)
    expect(regulator.regulate(tick_results: fields)).to include(signals: {}, previous_cognitive_health: 0.2)
  end

  it 'uses a maintenance receipt once for the active boot and keeps the generation out of phase state' do
    allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:last_maintenance_summary)
      .with(**boot).and_return(receipt)
    handler = handlers.fetch(:homeostasis_regulation)
    first = handler.call(state: {}, signals: [], prior_results: previous)
    second = handler.call(state: {}, signals: [], prior_results: previous)
    expect(first[:signals]).to have_key(:memory_health)
    expect(second[:signals]).not_to have_key(:memory_health)
    expect(phase_state[:maintenance]).to eq(agent_id: 'agent-a', maintained_at: receipt[:maintained_at])
    expect(previous[:memory_consolidation]).to eq(status: :deferred, reason: :background_decay_actor)
  end

  it 'leaves maintenance deferred without a current Memory binding' do
    allow(Legion::Gaia).to receive(:memory_snapshot_scope).and_return(nil)
    expect(Legion::Extensions::Agentic::Memory::Trace).not_to receive(:last_maintenance_summary)
    result = handlers.fetch(:homeostasis_regulation).call(state: {}, signals: [], prior_results: previous)
    expect(result[:signals]).not_to have_key(:memory_health)
    expect(phase_state).not_to have_key(:maintenance)
  end

  it 'retries when regulation did not consume a completed receipt' do
    allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:last_maintenance_summary)
      .with(**boot).and_return(receipt)
    handler = handlers.fetch(:homeostasis_regulation)
    allow(regulator).to receive(:regulate).and_return({ success: false })
    failed = handler.call(state: {}, signals: [], prior_results: previous)
    expect(failed[:status]).to eq(:failed)
    allow(regulator).to receive(:regulate).and_call_original
    retry_result = handler.call(state: {}, signals: [], prior_results: previous)
    expect(retry_result[:signals]).to have_key(:memory_health)
  end

  it 'never gives a shared receipt to private ticks' do
    expect(Legion::Extensions::Agentic::Memory::Trace).not_to receive(:last_maintenance_summary)
    result = handlers.fetch(:homeostasis_regulation).call(state: {}, signals: [{ source_type: :human_direct }],
                                                          prior_results: previous)
    expect(result[:signals]).not_to have_key(:memory_health)
  end
end
