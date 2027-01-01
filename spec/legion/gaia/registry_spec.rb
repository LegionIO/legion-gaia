# frozen_string_literal: true

require 'legion/extensions/agentic/inference/prediction'

RSpec.describe Legion::Gaia::Registry do
  subject(:registry) { described_class.instance }

  let(:attention) do
    Module.new do
      def filter_signals(signals:, **)
        @seen = (@seen || 0) + signals.size
        { filtered: signals, seen: @seen }
      end
    end
  end

  let(:tick) do
    Module.new do
      def execute_tick(enabled_optional_phases: [], **)
        { enabled: enabled_optional_phases }
      end
    end
  end

  before do
    registry.reset!
    allow(Legion::Gaia::PhaseWiring).to receive(:resolve_runner_class).and_return(nil)
    allow(Legion::Gaia::PhaseWiring).to receive(:resolve_runner_class)
      .with(ext_sym: :Attention, runner_sym: :Attention).and_return(attention)
    allow(Legion::Gaia::PhaseWiring).to receive(:resolve_runner_class)
      .with(ext_sym: :Tick, runner_sym: :Orchestrator).and_return(tick)
  end

  after { registry.reset! }

  it 'reports only demonstrated identity evidence from this owner and the currently loaded mind' do
    registry.discover
    allow(Legion::Gaia).to receive(:mind).and_return(Object.new)
    allow(Legion::Gaia).to receive(:identity_check).and_return(entropy: 0.35, observation_count: 4)
    handler = registry.phase_handlers_for(identity: 'alice').fetch(:identity_entropy_check)
    evidence = handler.call(state: {}, signals: [{ value: 'hello' }], prior_results: {})
    registry.record_tick_result(identity: 'alice', result: { results: { identity_entropy_check: evidence } })
    status = registry.capabilities_for(identity: 'alice')[:identity_entropy_check]
    expect(status).to include(ready: true, loaded: true)
    expect(status[:last_meaningful_outcome]).to include(entropy: 0.35, observation_count: 4)
    expect(registry.capabilities_for(identity: 'bob')[:identity_entropy_check]).to include(ready: false)

    allow(Legion::Gaia).to receive(:mind).and_return(nil)
    expect(registry.capabilities_for(identity: 'alice')[:identity_entropy_check])
      .to include(ready: false, loaded: false, reason: :mind_unavailable)
  end

  it 'retains live runner state across rediscovery while separating two humans and anonymous work' do
    registry.discover
    alice = registry.runner_instances_for(identity: 'alice')[:Attention_Attention]
    bob = registry.runner_instances_for(identity: 'bob')[:Attention_Attention]
    alice.filter_signals(signals: [{ value: 'one' }])
    registry.rediscover

    retained = registry.runner_instances_for(identity: 'alice')[:Attention_Attention]
    expect(retained.filter_signals(signals: [{ value: 'two' }])[:seen]).to eq(2)
    expect(bob.filter_signals(signals: [{ value: 'bob' }])[:seen]).to eq(1)
    expect(registry.runner_instances[:Attention_Attention].filter_signals(signals: [])[:seen]).to eq(0)
  end

  it 'refuses tick opt-in when an old provider would silently swallow the keyword' do
    old_tick = Module.new do
      def execute_tick(**)
        { ignored: true }
      end
    end
    allow(Legion::Gaia::PhaseWiring).to receive(:resolve_runner_class)
      .with(ext_sym: :Tick, runner_sym: :Orchestrator).and_return(old_tick)
    registry.discover
    expect(registry.supported_optional_phases(identity: 'alice', requested: [:global_workspace])).to eq([])
  end

  it 'does not activate optional phases merely because their providers are loaded' do
    registry.discover
    expect(registry.supported_optional_phases(identity: 'alice', requested: [])).to eq([])
    expect(registry.supported_optional_phases(identity: 'alice',
                                              requested: [:global_workspace])).to eq([:global_workspace])
    expect do
      registry.supported_optional_phases(identity: 'alice', requested: [:free_energy])
    end.to raise_error(ArgumentError)
  end

  it 'requires demonstrated meaningful work and preserves its last outcome through a later budget skip' do
    registry.discover
    before = registry.capabilities_for(identity: 'alice')[:sensory_processing]
    expect(before).to include(loaded: true, ready: false)
    registry.record_tick_result(
      result: { results: { sensory_processing: { filtered: [{ value: 'input' }], status: :completed } } },
      identity: 'alice', conversation_id: 'c1'
    )
    after = registry.capabilities_for(identity: 'alice')[:sensory_processing]
    expect(after).to include(ready: true)
    expect(registry.capabilities_for(identity: 'bob')[:sensory_processing]).to include(ready: false)

    registry.record_tick_result(result: { results: {}, phases_skipped: [:sensory_processing] }, identity: 'alice',
                                conversation_id: 'c1')
    skipped = registry.capabilities_for(identity: 'alice')[:sensory_processing]
    expect(skipped).to include(ready: false, status: :budget_skipped, reason: :tick_budget_exhausted)
    expect(skipped[:last_meaningful_at]).to eq(after[:last_meaningful_at])
  end

  it 'consumes demonstrated metacognition instead of treating loaded constants as readiness' do
    registry.discover
    registry.record_tick_result(identity: 'alice', conversation_id: 'c1', result: {
                                  results: {
                                    sensory_processing: { filtered: [{ value: 'input' }] },
                                    metacognition: { cognitive: { health: 0.6 }, demonstrated_capabilities: {
                                      sensory_processing: { status: :completed, ready: true }
                                    } }
                                  }
                                })
    capability = registry.capabilities_for(identity: 'alice')[:sensory_processing]
    expect(capability[:metacognition]).to eq(status: :completed, ready: true)
    outcome = registry.capabilities_for(identity: 'alice')[:metacognition][:last_meaningful_outcome]
    expect(outcome).to include(cognitive_health: 0.6,
                               assessments: { sensory_processing: { status: :completed, ready: true } })
  end

  it 'returns only the requested human/conversation snapshot and does not expose mutable internal state' do
    registry.record_tick_result(
      result: { results: { memory_retrieval: { traces: [{ trace: { trace_id: 'alice-secret' } }] } } },
      identity: 'alice', conversation_id: 'one'
    )
    registry.record_tick_result(result: { results: { sensory_processing: { filtered: [{ value: 'other' }] } } },
                                identity: 'bob', conversation_id: 'two')
    snapshot = registry.tick_result_for(identity: 'alice', conversation_id: 'one')
    snapshot[:results][:memory_retrieval][:traces].clear
    expect(registry.tick_result_for(identity: 'alice', conversation_id: 'two')).to be_nil
    expect(registry.tick_result_for(identity: 'alice', conversation_id: 'one').dig(:results, :memory_retrieval,
                                                                                   :traces))
      .to eq([{ trace: { trace_id: 'alice-secret' } }])
  end

  it 'reads a published exchange while the scheduler is still checking the idle clock' do
    resume = scheduler = nil
    entered = Queue.new
    resume = Queue.new
    host = double('tick host')
    allow(host).to receive(:idle_transition) do
      entered << true
      raise 'idle check still waiting' unless resume.pop(timeout: 5)

      { due: false }
    end
    scope = { identity: 'alice', conversation_id: 'one', context_key: 'global' }
    result = { results: {}, exchange_id: 'one', individuality: { recorded: true } }
    registry.record_tick_result(**scope, host: host, result: result)
    scheduler = Thread.new { registry.next_idle_context }
    expect(entered.pop(timeout: 2)).to be(true)
    expect(registry.tick_result_for(**scope, exchange_id: 'one')).to eq(result)
    expect(scheduler).to be_alive
  ensure
    resume << true if resume
    scheduler&.value
  end

  it 'does not deserialize an unrelated exchange on the inference path' do
    scope = { identity: 'alice', conversation_id: 'one' }
    registry.record_tick_result(**scope, result: { results: {}, exchange_id: 'prior' })
    expect(Marshal).not_to receive(:load)
    expect(registry.tick_result_for(**scope, exchange_id: 'current')).to be_nil
  end

  it 'removes scoped state and snapshots so rediscovery cannot restore a forgotten host' do
    registry.discover
    host = registry.runner_instances_for(identity: 'alice')[:Attention_Attention]
    host.filter_signals(signals: [{ value: 'private' }])
    registry.record_tick_result(result: { results: { sensory_processing: { filtered: [{ value: 'private' }] } } },
                                identity: 'alice', conversation_id: 'one')
    registry.erase_identity!(identity: 'alice')
    registry.rediscover
    restored = registry.runner_instances_for(identity: 'alice')[:Attention_Attention]
    expect(restored.filter_signals(signals: [])[:seen]).to eq(0)
    expect(registry.tick_result_for(identity: 'alice', conversation_id: 'one')).to be_nil
  end

  it 'isolates idle results by project and owner generation during a burst from another person' do
    result = { results: { memory_retrieval: { traces: [] } } }
    generation = 'a' * 64
    Legion::Settings.with_overlay(gaia: { tick: { history_capacity: 4 } }) do
      %w[first second].each do |key|
        registry.record_tick_result(result: result.merge(tick_id: key), identity: 'alice', generation: generation,
                                    context_key: key)
      end
      12.times do |index|
        registry.record_tick_result(result: result, identity: 'bob', conversation_id: "c#{index}")
      end
      lookup = { identity: 'alice', conversation_id: nil, generation: generation }
      expect(registry.tick_result_for(**lookup)).to be_nil
      expect(registry.tick_result_for(**lookup, context_key: 'first')[:tick_id]).to eq('first')
      expect(registry.tick_result_for(**lookup, context_key: 'second')[:tick_id]).to eq('second')
      expect(registry.tick_result_for(**lookup, generation: 'b' * 64, context_key: 'first')).to be_nil
      expect(registry.tick_result_for(identity: 'bob', conversation_id: 'c0')).to be_nil
      expect(registry.tick_result_for(identity: 'bob', conversation_id: 'c11')).not_to be_nil
      registry.clear_tick_results!(identity: 'alice', context_key: 'first')
      expect(registry.tick_result_for(**lookup, context_key: 'first')).to be_nil
      expect(registry.tick_result_for(**lookup, context_key: 'second')).not_to be_nil
      registry.erase_identity!(identity: 'alice')
      expect(registry.tick_result_for(**lookup, context_key: 'second')).to be_nil
    end
  end

  describe 'verified outcome consumption' do
    let(:evidence) { { source: :human_confirmation, observed_outcome: 'deployment completed' } }
    let(:claim) { { domain: 'deploy', description: 'The health check will pass', expected_outcome: true } }

    let(:volition) do
      Module.new do
        def form_intentions(**)
          { new_intentions: [{ intention_id: 'i1', goal: 'deploy carefully' }],
            current_intention: { intention_id: 'i1', goal: 'deploy carefully' } }
        end

        def complete_intention(intention_id:, **)
          @completed = (@completed || 0) + 1
          { status: :completed, intention_id: intention_id, completion_count: @completed }
        end
      end
    end

    before do
      allow(Legion::Gaia).to receive(:agent_id).and_return('instance-a')
      allow(Legion::Gaia::BondRegistry).to receive(:blocked?).and_return(false)
      allow(Legion::Gaia::PhaseWiring).to receive(:resolve_runner_class)
        .with(ext_sym: :Volition, runner_sym: :Volition).and_return(volition)
      registry.discover
      registry.record_tick_result(identity: 'alice', conversation_id: 'c1', exchange_id: 'e1', result: {
                                    results: { action_selection: {
                                      new_intentions: [{ intention_id: 'i1', goal: 'deploy carefully' }],
                                      task_completed: false
                                    } }
                                  })
    end

    it 'does not complete an intention from a proposal, another exchange, or another human' do
      expect(registry.record_outcome(identity: 'alice', exchange_id: 'e1', outcome: :completed, intention_id: 'i1'))
        .to include(reason: :unverified_outcome)
      wrong_exchange = registry.record_outcome(
        identity: 'alice', exchange_id: 'e2', outcome: :completed, intention_id: 'i1', verified: true, actual: evidence
      )
      wrong_human = registry.record_outcome(identity: 'bob', exchange_id: 'e1', outcome: :completed, intention_id: 'i1',
                                            verified: true, actual: evidence)
      expect(wrong_exchange[:intention]).to include(reason: :unmatched_outcome)
      expect(wrong_human[:intention]).to include(reason: :unmatched_outcome)
    end

    it 'limits pending outcomes per owner and keeps the newest verified correlation' do
      Legion::Settings.with_overlay(gaia: { tick: { pending_outcome_limit: 1 } }) do
        actions = { new_intentions: [{ intention_id: 'i2', goal: 'check receipts' }] }
        registry.record_tick_result(identity: 'alice', conversation_id: 'c1', exchange_id: 'e2',
                                    result: { results: { action_selection: actions } })
        details = { identity: 'alice', conversation_id: 'c1', outcome: :completed, verified: true, actual: evidence }
        expect(registry.record_outcome(**details, intention_id: 'i1', exchange_id: 'e1')[:intention])
          .to include(reason: :unmatched_outcome)
        expect(registry.record_outcome(**details, intention_id: 'i2', exchange_id: 'e2')[:intention])
          .to include(status: :completed, goal: 'check receipts')
      end
    end

    it 'completes the matching live intention exactly once' do
      first = registry.record_outcome(identity: 'alice', exchange_id: 'e1', outcome: :completed, intention_id: 'i1',
                                      conversation_id: 'c1', verified: true, actual: evidence)
      duplicate = registry.record_outcome(identity: 'alice', exchange_id: 'e1', outcome: :completed, intention_id: 'i1',
                                          conversation_id: 'c1', verified: true, actual: evidence)
      expect(first[:intention]).to include(
        status: :completed, completion_count: 1, evidence_source: :human_confirmation, goal: 'deploy carefully'
      )
      expect(duplicate[:intention]).to include(reason: :already_resolved)
    end

    it 'resolves only a matching scoped prediction and rejects duplicate attribution' do
      prediction = Module.new do
        def predict(identity:, agent_id:, description: nil, context: {}, **)
          @claims ||= {}
          @claims[[agent_id, identity]] = { description: description, context: context }
          { prediction_id: 'p1', confidence: 0.8 }
        end

        def resolve_prediction(prediction_id:, outcome:, identity:, agent_id:, actual: nil, **)
          claim = @claims.fetch([agent_id, identity])
          matches = actual == claim.dig(:context, :prediction_claim, :expected_outcome)
          return { resolved: false } unless outcome == (matches ? :correct : :incorrect)

          @resolved_count = (@resolved_count || 0) + 1
          { resolved: true, prediction_id: prediction_id, description: claim[:description],
            outcome: outcome, count: @resolved_count }
        end
      end
      allow(Legion::Gaia::PhaseWiring).to receive(:resolve_runner_class)
        .with(ext_sym: :Prediction, runner_sym: :Prediction).and_return(prediction)
      registry.rediscover
      generated = registry.phase_handlers_for(identity: 'alice')[:prediction_engine].call(
        state: {}, signals: [{ value: 'deploy now', context_key: 'a' * 64 }], prior_results: {},
        identity: 'alice', conversation_id: 'c1',
        exchange_id: 'e1', prediction_request: claim
      )
      registry.record_tick_result(identity: 'alice', conversation_id: 'c1', exchange_id: 'e1',
                                  result: { results: { prediction_engine: generated } })
      observed = { source: :human_confirmation, observed_outcome: false }
      report = lambda do |identity: 'alice', conversation_id: 'c1', context_key: ('a' * 64), outcome: :incorrect, **|
        registry.record_outcome(identity: identity, conversation_id: conversation_id, context_key: context_key,
                                exchange_id: 'e1', prediction_id: 'p1', outcome: outcome, verified: true,
                                actual: observed)
      end
      contradictory = report.call(outcome: :correct)
      wrong = report.call(identity: 'bob')
      wrong_thread = report.call(conversation_id: 'c2')
      wrong_project = report.call(context_key: 'b' * 64)
      first = report.call
      duplicate = report.call
      expect(wrong[:prediction]).to include(reason: :unmatched_outcome)
      expect(wrong_thread[:prediction]).to include(reason: :unmatched_outcome)
      expect(wrong_project[:prediction]).to include(reason: :unmatched_outcome)
      expect(contradictory[:prediction]).to include(reason: :outcome_comparison_mismatch)
      expect(first[:prediction]).to include(
        resolved: true, outcome: :incorrect, count: 1, evidence_source: :human_confirmation,
        prediction_claim: generated[:prediction_claim], observed_outcome: false
      )
      expect(duplicate[:prediction]).to include(reason: :already_resolved)
    end

    it 'scopes real prediction history and removes pending and graded evidence from the original live runner' do
      allow(Legion::Gaia::PhaseWiring).to receive(:resolve_runner_class)
        .with(ext_sym: :Prediction, runner_sym: :Prediction)
        .and_return(Legion::Extensions::Agentic::Inference::Prediction::Runners::Prediction)
      registry.rediscover
      runner = registry.runner_instances_for(identity: 'alice').fetch(:Prediction_Prediction)
      handler = registry.phase_handlers_for(identity: 'alice').fetch(:prediction_engine)
      request = { domain: 'deploy', description: 'sensitive description', expected_outcome: 'sensitive answer' }
      generated = handler.call(identity: 'alice', conversation_id: 'c1', exchange_id: 'e1', state: {},
                               signals: [{ value: 'sensitive text' }], prior_results: {}, prediction_request: request)
      registry.record_tick_result(identity: 'alice', conversation_id: 'c1', exchange_id: 'e1',
                                  result: { results: { prediction_engine: generated } })
      expect(runner.pending_predictions(identity: 'alice', agent_id: 'instance-a')[:predictions].to_s)
        .not_to include('sensitive')
      expect(runner.pending_predictions(identity: 'alice', agent_id: 'instance-b')[:count]).to eq(0)
      report = registry.record_outcome(
        identity: 'alice', conversation_id: 'c1', exchange_id: 'e1', prediction_id: generated[:prediction_id],
        outcome: :correct, verified: true, actual: { source: :human_confirmation, observed_outcome: 'sensitive answer' }
      )
      expect(report[:prediction]).to include(resolved: true)
      expect(report.to_s).not_to include('sensitive')
      expect(runner.prediction_accuracy(identity: 'alice', agent_id: 'instance-a', domain: 'deploy'))
        .to include(accuracy: 1.0, total_outcomes: 1)
      expect(runner.prediction_accuracy(identity: 'alice', agent_id: 'instance-a', domain: 'other')[:total_outcomes])
        .to eq(0)

      pending = handler.call(identity: 'alice', conversation_id: 'c1', exchange_id: 'e2', state: {},
                             signals: [{ value: 'another' }], prior_results: {}, prediction_request: request)
      expect(pending).to include(accuracy: 1.0, total_outcomes: 1)
      expect(pending[:confidence]).to be_within(0.001).of(2.0 / 3)
      expect(registry.erase_identity!(identity: 'alice')).to include(erased: true)
      expect(runner.pending_predictions(identity: 'alice', agent_id: 'instance-a')[:count]).to eq(0)
      expect(runner.prediction_accuracy(identity: 'alice', agent_id: 'instance-a')[:total_outcomes]).to eq(0)
    end

    it 'refuses to grade a heuristic prediction or an unauthenticated machine-success-shaped report' do
      registry.record_tick_result(identity: 'alice', conversation_id: 'c1', exchange_id: 'e1',
                                  result: { results: { prediction_engine: { prediction_id: 'heuristic', confidence: 0.8,
                                                                            outcome_verifiable: false } } })
      heuristic = registry.record_outcome(identity: 'alice', exchange_id: 'e1', prediction_id: 'heuristic',
                                          conversation_id: 'c1', outcome: :correct, verified: true, actual: evidence)
      unsupported = registry.record_outcome(identity: 'alice', exchange_id: 'e1', intention_id: 'i1',
                                            outcome: :completed, verified: true,
                                            actual: {
                                              source: :provider_completion, observed_outcome: 'tool requested'
                                            })
      missing_observation = registry.record_outcome(
        identity: 'alice', exchange_id: 'e1', intention_id: 'i1', outcome: :completed, verified: true,
        actual: { source: :human_confirmation }
      )
      expect(heuristic[:prediction]).to include(reason: :unverifiable_prediction)
      expect(unsupported).to include(reason: :outcome_evidence_required)
      expect(missing_observation).to include(reason: :outcome_evidence_required)
    end
  end
end
