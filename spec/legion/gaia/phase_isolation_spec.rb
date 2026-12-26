# frozen_string_literal: true

require 'legion/extensions/agentic/executive/volition'
require 'legion/extensions/agentic/integration/global_workspace'
require 'legion/extensions/agentic/self/reflection'

RSpec.describe Legion::Gaia::Registry do
  let(:registry) { Class.new(described_class).instance }
  let(:other) { Class.new(described_class).instance }
  let(:owner) { 'reader' }
  let(:scope) { { identity: owner, conversation_id: 'thread', context_key: 'global' } }
  let(:generation) { 'a' * 64 }

  before do
    allow(Legion::Gaia).to receive(:agent_id).and_return('local-agent')
    allow(Legion::Gaia::BondRegistry).to receive(:blocked?).and_return(false)
    allow(Legion::Gaia::PhaseWiring).to receive(:resolve_runner_class).and_call_original
    allow(Legion::Gaia::PhaseWiring).to receive(:resolve_runner_class)
      .with(ext_sym: :Prediction, runner_sym: :Prediction).and_return(nil)
  end

  def competition(conversation:, scores:)
    options = scope.merge(conversation_id: conversation, exchange_id: conversation)
    rows = scores.each_with_index.map do |score, index|
      options.merge(source_type: :human_direct, attention_score: score, value: "#{conversation}-#{index}")
    end
    prior = { sensory_processing: { status: :completed, filtered: rows } }
    handler = registry.phase_handlers_for(identity: owner).fetch(:global_workspace)
    handler.call(state: {}, signals: rows, prior_results: prior, **options)
  end

  it 'discards tied private candidates before a weaker winner is considered in another conversation' do
    expect(competition(conversation: 'first', scores: [0.9, 0.9])).to include(status: :skipped, reason: :no_winner)
    winner = competition(conversation: 'next', scores: [0.4])
    expect(winner).to include(status: :completed, submitted: 1)
    state = Legion::Gaia::PhaseWiring.build_cognitive_state(prior_results: { global_workspace: winner })
    expect(state.dig(:curiosity, :top_question)).to eq('next-0')
    workspace = registry.runner_instances_for(identity: owner).fetch(:GlobalWorkspace_GlobalWorkspace)
    expect(workspace.workspace_stats.dig(:stats, :competitors)).to eq(0)
    expect(workspace.broadcast_history[:total]).to eq(0)
  end

  def remember(target:, recorded: true, prior: nil, **fields)
    turn = scope.merge(exchange_id: 'first').merge(fields)
    handler = target.phase_handlers_for(identity: turn.fetch(:identity)).fetch(:post_tick_reflection)
    prior ||= { prediction_engine: { status: :completed, confidence: 0.05 } }
    reflection = handler.call(state: {}, signals: [turn], prior_results: prior, **turn)
    result = { results: { post_tick_reflection: reflection }, individuality: { recorded: recorded } }
    target.record_tick_result(result: result, generation: generation, **turn)
    reflection
  end

  def corrective(target: registry, handler: nil, epoch: generation, confirmed: true, **fields)
    turn = scope.merge(exchange_id: 'second').merge(fields)
    input = turn.merge(source_type: :human_direct, value: 'confirm the release', salience: 0.5)
    observation = turn.merge(generation: epoch, event_id: 'b' * 64, observed_exchange_id: turn[:exchange_id])
    handler ||= target.phase_handlers_for(identity: turn[:identity]).fetch(:action_selection)
    outcome = handler.call(state: {}, signals: [input], partner_observations: confirmed ? [observation] : [],
                           prior_results: { sensory_processing: { filtered: [input] } },
                           previous_reflection: { health: 0, pending_adaptations: 99 }, **turn)
    outcome.dig(:drives, :corrective)
  end

  it 'applies measured reflection to a later Executive drive only in the authorized registry and turn scope' do
    expect(remember(target: registry)).to include(status: :completed)
    expect(corrective).to be_positive
    expect(corrective(target: other)).to eq(0.0)
    expect(corrective(identity: 'someone-else')).to eq(0.0)
    expect(corrective(conversation_id: 'other')).to eq(0.0)
    expect(corrective(context_key: 'c' * 64)).to eq(0.0)
    expect(corrective(epoch: 'd' * 64)).to eq(0.0)
    expect(corrective(exchange_id: 'first')).to eq(0.0)
    expect(corrective(confirmed: false)).to eq(0.0)
    allow(Legion::Gaia).to receive(:agent_id).and_return('other-agent')
    expect(corrective).to eq(0.0)
  end

  it 'preserves independent histories across rediscovery and clears retained handlers on reset or erasure' do
    remember(target: registry)
    remember(target: other)
    left = registry.phase_handlers_for(identity: owner).fetch(:action_selection)
    right = other.phase_handlers_for(identity: owner).fetch(:action_selection)
    before = corrective(target: other)
    registry.reset!
    other.discover
    expect(corrective(handler: left)).to eq(0.0)
    expect(corrective(target: other)).to eq(before)
    expect(before).to be_positive
    other.erase_identity!(identity: owner)
    expect(corrective(handler: right)).to eq(0.0)
    expect(corrective(target: other)).to eq(0.0)
  end

  it 'isolates the temporary health scores of different projects for one person' do
    remember(target: registry)
    input = { context_key: 'c' * 64, prior: { emotional_evaluation: { status: :completed, stability: 0.95 } } }
    after_other_project = remember(target: registry, **input)
    clean = remember(target: other, **input)
    expect(after_other_project).to include(status: :completed, total_reflections: 0)
    expect(after_other_project[:cognitive_health]).to eq(clean[:cognitive_health])
  end

  it 'requires a committed human turn and a measured successful phase, respecting the live retention bound' do
    remember(target: registry, recorded: false)
    remember(target: registry, prior: { prediction_engine: { status: :failed, confidence: 0.05 } })
    expect(corrective).to eq(0.0)
    Legion::Settings.with_overlay(gaia: { tick: { signal_history_capacity: 1 } }) do
      remember(target: registry)
      remember(target: registry, conversation_id: 'new')
      expect(corrective).to eq(0.0)
      expect(corrective(conversation_id: 'new')).to be_positive
    end
    Legion::Settings.with_overlay(gaia: { tick: { signal_history_capacity: 0 } }) do
      expect(corrective(conversation_id: 'new')).to eq(0.0)
    end
    expect(corrective(conversation_id: 'new')).to eq(0.0)
  end

  it 'retains concurrent reflection summaries without sharing an exchange or replaying its own outcome' do
    history = Legion::Gaia::PhaseWiring::ReflectionHistory.new
    start = Queue.new
    scopes = Array.new(12) do |index|
      { identity: nil, conversation_id: "chat-#{index}", context_key: nil, generation: nil }
    end
    workers = scopes.each_with_index.map do |key, index|
      Thread.new do
        start.pop
        result = { status: :completed, cognitive_health: 0.5, reflections_generated: index }
        history.remember(**key, exchange_id: 'first', reflection: result)
      end
    end
    workers.size.times { start << true }
    workers.each(&:value)
    scopes.each_with_index do |key, index|
      expect(history.previous(**key, exchange_id: 'first')).to be_empty
      expect(history.previous(**key, exchange_id: 'next')).to include(health: 0.5, pending_adaptations: index)
    end
    history.clear!
    expect(history.previous(**scopes.first, exchange_id: 'next')).to be_empty
  end
end
