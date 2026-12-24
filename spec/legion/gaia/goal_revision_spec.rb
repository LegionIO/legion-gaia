# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'
require 'legion/extensions/agentic/executive/goal_management'
require 'legion/gaia/mind/goal_context'
require 'legion/gaia/mind/store'
require 'legion/json'

RSpec.describe Legion::Gaia::Mind::GoalContext do
  let(:owner) do
    { agent_id: 'local-agent', identity: Digest::SHA256.hexdigest('owner'),
      generation: Digest::SHA256.hexdigest('project') }
  end
  let(:store) { instance_double(Legion::Gaia::Mind::Store, agent_id: owner[:agent_id]) }
  let(:facts) { [] }
  let(:executive) { Legion::Extensions::Agentic::Executive::GoalManagement }
  let(:context) do
    described_class.new(store: store, owner: owner[:identity], scope: owner[:generation],
                        support: ->(**) { [] }, knowledge: -> { { facts: facts } })
  end

  def need(topic:, kind: 'need', **)
    { id: Digest::SHA256.hexdigest("need-#{topic}"), source: 'explicit', kind: kind, topic: topic,
      value: "Review the color and size of the #{topic} samples", scope: 'project', confidence: 1.0,
      evidence_ids: [Digest::SHA256.hexdigest("input-#{topic}")] }
  end

  def review(**command)
    state = executive.pursue(**owner, domain: 'work', facts: facts, snapshot: @snapshot, **command)
    @snapshot = Legion::JSON.load(Legion::JSON.dump(state[:snapshot]))
    expect(executive.valid_pursuit?(**owner, snapshot: @snapshot)).to be(true)
    state
  end

  def choose(state:, **)
    context.choose(**owner, needs: state[:needs], history: state[:history], imprint: nil)
  end

  def original(state:, **)
    Legion::Extensions::Agentic::Self.choose_initiative(**owner, needs: state[:needs], history: state[:history])
  end

  def prepare(topic:, decision:, blocked: false, **)
    state = review(selection: decision)
    plan = { objective: "Inspect the #{topic} samples.", benefit: 'Compare the sample lots.',
             steps: ['Inspect the sample color.', 'Compare the sample size.'],
             criteria: ['Identify color variations.', 'Explain the size differences.'] }
    sentences = ["Check each #{topic} sample for color variations.", 'Record size differences against the baseline.']
    draft = { title: "Compare #{topic} samples", body: sentences.join(' ') }
    check = { passed: true, quotes: sentences, reason: 'Both color variations and size differences are covered.' }
    replies = blocked ? [plan, draft, {}, {}] : [plan, draft, check]
    replies.each_with_index do |reply, index|
      step = state.fetch(:next_step).slice(:stage, :goal_id, :attempt_id)
      state = review(event: step.merge(id: "event-#{topic}-#{index}", result: reply))
    end
    expect(state[:reason]).to eq(blocked ? :blocked : :ready)
  end

  def decline(topic:, **)
    goal = review[:goals].find { |item| item[:topic] == topic }
    expect(goal).to include(status: 'ready', verified: true)
    event = { stage: 'feedback', goal_id: goal[:id], outcome: 'unhelpful', source: 'human', id: "human-#{topic}" }
    expect(review(event: event)).to include(reason: :unhelpful)
    expect(review(event: event)).to include(changed: false)
  end

  # Allow two checked samples to await a human judgment. This leaves
  # technical competence ahead of reported benefit throughout the six trials.
  def next_need(**)
    topics = %w[paper clay glass wood paint textile]
    topics.each_with_index do |topic, index|
      facts << need(topic: topic)
      decision = choose(state: review)
      expect(decision[:approach]).to eq('checklist')
      prepare(topic: topic, decision: decision)
      decline(topic: topics[index - 2]) if index >= 2
    end
    topics.last(2).each { |topic| decline(topic: topic) }
    facts << need(topic: 'garden')
    review
  end

  it 'uses only the Self replay without a candidate and only evaluates revisions for a chosen need' do
    attempts = Legion::Extensions::Agentic::Learning::OutcomeListener::Helpers::InitiativeAttempts
    expect(attempts).to receive(:replay).twice.and_call_original
    expect(Legion::Extensions::MindGrowth::Runners::Analyzer).to receive(:recommend_revision).once.and_call_original
    expect(choose(state: review)).to include(status: :abstained)
    facts << need(topic: 'glass')
    expect(choose(state: review)).to include(status: :chosen, approach: 'checklist')
  end

  it 'changes the seventh approach while preserving Self scores and both kinds of receipt' do
    state = next_need
    base = original(state: state)
    expect(base).to include(approach: 'checklist', reason: :human_benefit)
    evidence = base[:scores].find { |row| row[:approach] == 'checklist' }
    expect(evidence[:technical]).to include(attempts: 6, successes: 6)
    expect(evidence[:benefit]).to include(reports: 6, helpful: 0)
    expect(base[:outcome_ids].uniq.size).to eq(12)

    messages = []
    allow(context.log).to receive(:info) { |&message| messages << message.call }
    decision = choose(state: state)
    expect(decision).to eq(base.merge(approach: 'draft', reason: :revised_after_feedback))
    expect(messages).to contain_exactly(include('action=revise_approach', 'from=checklist', 'to=draft'))
    adopted = review(selection: decision)
    expect(adopted[:selected]).to include(approach: 'draft', need_id: base[:need_id])
    expect(adopted[:snapshot][:goals].last[:basis]).to eq('revised_after_feedback')
  end

  it 'preserves a reviewed explicit preference for the original approach' do
    next_need
    facts << facts.last.merge(id: Digest::SHA256.hexdigest('preference'), kind: 'preference',
                              approach: 'checklist', value: 'I prefer a checklist.')
    state = review
    expect(state[:needs].first[:preferred_approach]).to eq('checklist')
    expect(choose(state: state)).to eq(original(state: state))
  end

  it 'keeps a reviewed work format on that need despite a contrary recommendation from prior grades' do
    expect(choose(state: next_need)).to include(approach: 'draft', reason: :revised_after_feedback)
    facts.last[:deliverable_requirement] = { format: 'checklist', criteria: ['Record size differences.'] }
    state = review
    expect(state[:needs]).to contain_exactly(include(options: ['checklist'], clarifying_options: []))
    decision = choose(state:)
    expect(decision).to include(status: :chosen, approach: 'checklist')
    expect(decision.fetch(:scores)).to contain_exactly(include(approach: 'checklist'))
    expect(review(selection: decision)[:selected]).to include(approach: 'checklist', deliverable: 'checklist')
    expect(facts).not_to include(include(kind: 'preference'))
  end

  it 'binds a reserved plan to the original format and each requested condition' do
    allow(store).to receive(:digest) { |parts:| Digest::SHA256.hexdigest(Legion::JSON.dump(parts)) }
    fact = need(topic: 'garden')
    facts << fact
    goal = { id: 'draft', approach: 'checklist', need_id: fact[:id] }
    initial = context.plan(goal:)
    fact[:deliverable_requirement] = { format: 'checklist', criteria: [] }
    marked = context.plan(goal:)
    expect(marked[:revision]).not_to eq(initial[:revision])
    fact[:deliverable_requirement][:criteria] << 'Record size differences.'
    expect(context.plan(goal:)[:revision]).not_to eq(marked[:revision])
    fact.delete(:deliverable_requirement)
    expect(context.plan(goal:)).to eq(initial)
  end

  it 'rejects another owner and ignores foreign execution history in a fresh scope' do
    state = next_need
    other = owner.merge(identity: Digest::SHA256.hexdigest('another-owner'))
    expect(context.choose(**other, needs: state[:needs], history: state[:history], imprint: nil))
      .to include(status: :abstained, reason: :invalid_scope)
    foreign = executive.pursue(**other, domain: 'work', facts: [facts.last])
    alternate = described_class.new(store: store, owner: other[:identity], scope: other[:generation],
                                    support: ->(**) { [] }, knowledge: -> { { facts: [facts.last] } })
    choice = alternate.choose(**other, needs: foreign[:needs], history: state[:history], imprint: nil)
    expect(choice).to include(approach: 'checklist', reason: :supported_need, outcome_ids: [])
  end

  it 'withholds revision when another checklist attempt did not reach verification' do
    state = next_need
    prepare(topic: 'garden', decision: original(state: state), blocked: true)
    facts << need(topic: 'metal')
    current = review
    expect(current[:history].count { |row| row[:kind] == 'attempt' }).to eq(7)
    expect(choose(state: current)).to eq(original(state: current))
  end

  it 'does not treat a previously blocked draft as untried' do
    facts << need(topic: 'metal', kind: 'opportunity')
    first = choose(state: review)
    expect(first[:approach]).to eq('draft')
    prepare(topic: 'metal', decision: first, blocked: true)
    state = next_need
    expect(state[:history].count { |row| row[:kind] == 'attempt' }).to eq(7)
    expect(choose(state: state)).to eq(original(state: state))
    Legion::Settings.with_overlay(extensions: { agentic: { self: { initiative: { max_history: 18 } } } }) do
      expect(choose(state: state)).to include(approach: 'checklist')
    end
  end
end
