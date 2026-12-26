# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/mind_growth/helpers/phase_allocator'
require 'legion/extensions/mind_growth/runners/integration_tester'
require 'legion/extensions/mind_growth/runners/orchestrator'
require 'legion/extensions/mind_growth/runners/proposer'
require 'legion/extensions/mind_growth/runners/wirer'

RSpec.describe Legion::Gaia, 'Mind Growth verification' do
  include_context 'a verified GAIA partnership'

  let(:allocator) { Legion::Extensions::MindGrowth::Helpers::PhaseAllocator }
  let(:tester) { Legion::Extensions::MindGrowth::Runners::IntegrationTester }
  let(:wirer) { Legion::Extensions::MindGrowth::Runners::Wirer }
  let(:registry) { described_class.registry }
  let(:target) do
    { phase: :sensory_processing, ext_module: :Attention, runner_module: :Attention, fn: :filter_signals }
  end
  let(:provider) { 'lex-agentic-attention' }
  let(:proposer) { Legion::Extensions::MindGrowth::Runners::Proposer }
  let(:orchestrator) { Legion::Extensions::MindGrowth::Runners::Orchestrator }

  def reviewed_proposal(function:)
    record = Legion::Extensions::MindGrowth::Helpers::ConceptProposal.new(
      name: provider, module_name: 'AgenticAttention', category: :perception,
      description: 'Verify the installed filter', runner_methods: [{ name: function }]
    )
    dimensions = Legion::Extensions::MindGrowth::Helpers::Constants::EVALUATION_DIMENSIONS
    record.evaluate!(dimensions.to_h { |key| [key, 1.0] })
    expect(record.status).to eq(:approved)
    record.transition!(:passing)
    proposer.persist_proposal(record)
    record
  end

  def demonstrate
    frame = Legion::Gaia::InputFrame.new(content: 'Worker ready', channel_id: :cli,
                                         metadata: { source_type: :ambient, salience: 1.0 })
    expect(described_class.ingest(input_frame: frame)).to include(status: :signal_only)
    expect(described_class.heartbeat.dig(:results, :sensory_processing)).to include(status: :completed)
  end

  def live_state
    { ticks: described_class.tick_count, events: described_class.tick_history.size,
      queue: described_class.sensory_buffer.size, personal: report.slice(:observations, :goals, :selected_goal),
      phase_handlers: registry.phase_handlers.transform_values(&:object_id),
      attention: registry.runner_instances.fetch(:Attention_Attention).attention_status,
      registration: registry.capabilities_for(identity: nil)[:sensory_processing] }
  end

  it 'requires a demonstrated nonpersonal phase, never a private observation or a loaded constant alone' do
    expect(tester.benchmark_tick).to include(success: false)
    submit(text: 'Review the release.')
    expect(registry.capabilities_for(identity: person).dig(:sensory_processing, :ready)).to be(true)
    expect(tester.benchmark_tick).to include(success: false)
    demonstrate
    expect(tester.test_extension_in_tick(**target)).to include(success: true, valid_response: true)
  end

  it 'tests only the fixed synthetic fixture while keeping a queued human action and its goals intact' do
    demonstrate
    turn = { identity: person, content: 'For releases, always check rollback first.',
             conversation_id: 'private-thread', exchange_id: 'waiting' }
    expect(described_class.observe_turn(**turn)).to include(observed: true)
    before = live_state
    expect(before[:queue]).to eq(1)
    expect(before.dig(:personal, :selected_goal, :focus)).to eq('rollback')
    expect(wirer.wire_extension(extension_name: provider, **target)).to include(success: true, scope: :verification)
    result = tester.benchmark_tick(with_extension: provider, iterations: 3)
    expect(result).to include(success: true, scope: :isolated_phase, iterations: 3, extension: provider)
    expect(Legion::JSON.dump(result)).not_to include(person, 'private-thread', 'rollback', 'waiting')
    expect(tester.test_extension_in_tick(**target, test_args: { signals: [turn] })).to include(success: false)
    expect(tester.test_extension_in_tick(**target, fn: :focus_on)).to include(success: false)
    expect(tester.benchmark_tick(phase: :emotional_evaluation)).to include(success: false)
    expect(wirer.wire_extension(extension_name: 'other', **target)).to include(success: false)
    expect(live_state).to eq(before)
    expect(described_class.heartbeat).to include(identity: person, exchange_id: 'waiting')
    expect(described_class.sensory_buffer).to be_empty
  ensure
    wirer.unwire_extension(extension_name: provider)
  end

  it 'activates only the reviewed installed proposal, without changing pending human work' do
    store = Legion::Extensions::MindGrowth::Helpers::ProposalStore.new(rehydrate: false)
    allow(proposer).to receive(:proposal_store).and_return(store)
    accepted = reviewed_proposal(function: 'filter_signals')
    unsupported = reviewed_proposal(function: 'focus_on')
    expect(orchestrator.post_build_pipeline(proposal_id: accepted.id)).to include(activated: false)
    expect(accepted.status).to eq(:passing)
    demonstrate
    turn = described_class.observe_turn(identity: person, conversation_id: 'private', exchange_id: 'pending',
                                        content: 'For releases, always check rollback first.')
    expect(turn).to include(observed: true)
    before = live_state
    expect(orchestrator.post_build_pipeline(proposal_id: unsupported.id))
      .to include(activated: false, reason: :phase_not_registered)
    expect(store.get(unsupported.id).status).to eq(:passing)
    outcome = orchestrator.post_build_pipeline(proposal_id: accepted.id)
    expect(outcome).to include(success: true, activated: true, scope: :process)
    expect(outcome[:integration_test]).to include(phase: :sensory_processing, valid_response: true)
    expect(store.get(accepted.id).status).to eq(:active)
    expect(orchestrator.post_build_pipeline(proposal_id: accepted.id)).to include(skipped: true)
    expect(live_state).to eq(before)
    expect(described_class.heartbeat).to include(identity: person, exchange_id: 'pending')
    expect(described_class.sensory_buffer).to be_empty
  ensure
    wirer.unwire_extension(extension_name: provider)
  end

  it 'revokes the host binding and requires fresh readiness after a restart' do
    demonstrate
    target_revision = allocator.registration(phase: :sensory_processing).fetch(:revision)
    described_class.shutdown
    expect(tester.benchmark_tick).to include(success: false, reason: :gaia_not_available)
    described_class.boot(agent_id: agent)
    expect(tester.benchmark_tick).to include(success: false)
    demonstrate
    expect(tester.test_extension_in_tick(**target, revision: target_revision)).to include(success: false)
    expect(tester.benchmark_tick).to include(success: true)
  end

  it 'does not accept a disabled or blocked provider using old observations' do
    demonstrate
    [{ tick: { enabled: false } }, { mind_growth: { enabled: false } }, { agentic: { attention: { enabled: false } } },
     { blocked: [provider] }, { agentic: { blocked: ['lex-agentic-*'] } },
     { agentic: { allowed: ['lex-agentic-memory'] } }].each do |policy|
      Legion::Settings.with_overlay(extensions: policy) do
        expect(tester.benchmark_tick).to include(success: false)
      end
    end
    expect(tester.benchmark_tick).to include(success: true)
  end

  it 'does not run a substituted handler or inherit its predecessor’s readiness after rediscovery' do
    demonstrate
    alternative = Module.new do
      def filter_signals(**)
        raise 'unexpected execution'
      end
    end
    wiring = Legion::Gaia::PhaseWiring
    mapping = { ext_sym: :Attention, runner_sym: :Attention }
    allow(wiring).to receive(:resolve_runner_class).and_call_original
    allow(wiring).to receive(:resolve_runner_class).with(**mapping).and_return(alternative)
    registry.rediscover
    expect(tester.benchmark_tick).to include(success: false)
    allow(wiring).to receive(:resolve_runner_class).with(**mapping).and_call_original
    registry.rediscover
    expect(tester.benchmark_tick).to include(success: false)
    demonstrate
    expect(tester.benchmark_tick).to include(success: true)
  end
end
