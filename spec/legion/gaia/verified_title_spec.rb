# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'retrieval by prepared title' do
  include_context 'a verified GAIA partnership'

  let(:title) { 'Hall opening card' }
  let(:request) { 'Show me the saved hall opening card.' }
  let(:inputs) { [] }
  let(:titles) { { 'rehearsal' => title, 'concert' => 'Additional card' } }

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |messages:, **|
      expect(db.in_transaction?).to be(false)
      input = Legion::JSON.load(messages.last[:content])
      inputs << input
      { valid: true, data: answer(input:) }
    end
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      expect(db.in_transaction?).to be(false)
      input = Legion::JSON.load(messages.last[:content])
      inputs << input
      narration(text: Legion::JSON.dump(answer(input:)))
    end
  end

  def need(topic)
    "For every #{topic}, I need a short checklist before the audience arrives."
  end

  def answer(input:, **)
    topic = input.dig(:need, :topic)
    case input[:stage]
    when 'plan'
      { objective: "Prepare a short #{topic} checklist for audience arrival.",
        benefit: "The team can verify the #{topic} hall before admitting the audience.",
        steps: ['Identify the venue entrance condition.', 'Identify the safety condition.'],
        criteria: ['The checklist identifies a stage check.', 'The checklist covers the exit signs.'] }
    when 'work'
      { title: titles.fetch(topic),
        body: "Is the stage clear before the audience enters?\nAre all exit signs visible throughout #{topic}?" }
    when 'verify'
      { passed: true, quotes: input.dig(:artifact, :body).lines.map(&:strip),
        reason: 'The checklist covers both checks.' }
    else
      interpret(text: input[:human], prior: input[:prior])
    end
  end

  def interpret(text:, prior:, **)
    turn = { domain: 'general', topic: '', cues: [], relevant_ids: [], preferences: [], signals: [], concepts: [] }
    topic = titles.keys.find { |subject| need(subject) == text }
    if topic
      turn[:concepts] << { kind: 'need', topic:, value: "Audience arrival checklist for each #{topic}",
                           action: 'assert', scope: 'standing', ref: '', cues: [topic, 'audience'],
                           source: 'explicit', confidence: 0.95, evidence: text,
                           evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
                           review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
      turn[:direction] = { check: '', countercheck: '', evidence: '', ref: '' }
    else
      match = Array(prior).find { |row| row[:kind] == 'goal' }
      ref = match ? match[:ref] : 'p2'
      turn.merge!(relevant_ids: [ref], work_request: { ref:, evidence: text })
    end
    turn
  end

  def prepare(topic, **scope)
    submit(text: need(topic), thread: topic, **scope)
    expect(Array.new(3) { IndividualityDemo.idle_tick[:status] }).to eq(%i[planned drafted ready])
  end

  def ask(text: request, user: person, project: nil, **)
    id = SecureRandom.uuid
    submit(text:, user:, project:, thread: id, id:)
    Array(advice(user:, thread: id, id:)[:partner_context_items]).select { |item| item[:kind] == 'artifact' }
  end

  def one_product(&)
    Legion::Settings.with_overlay(gaia: { learning: { context: { max_prior_goals: 1 } } },
                                  extensions: { agentic: { language: { partner: { max_prior: 2 } } } }, &)
  end

  it 'finds the explicitly requested older draft before applying prior limits' do
    prepare('rehearsal')
    prepare('concert')
    restart
    expect(one_product { ask }).to contain_exactly(include(text: include(title, 'throughout rehearsal')))
    expect(inputs.last[:prior]).to contain_exactly(include(kind: 'need', topic: 'rehearsal'),
                                                   include(kind: 'goal', value: title, ref: 'p2'))
    expect(ask(text: 'Show me the saved short concert checklist for audience arrival.'))
      .to contain_exactly(include(text: include('Additional card', 'throughout concert')))
  end

  it 'keeps equivalent titles ambiguous when just one draft fits the configured limits' do
    titles['concert'] = 'HALL OPENING CARD'
    prepare('rehearsal')
    prepare('concert')
    restart
    expect(one_product { ask(text: 'Show me the saved Hall opening card for rehearsal.') }).to be_empty
    expect(Array(inputs.last[:prior])).to be_empty
  end

  it 'does not reuse the requested revision to reveal a different draft' do
    prepare('rehearsal')
    prepare('concert')
    store = Legion::Gaia::Mind::Store.new(database: db, agent_id: agent)
    state = store.read(identity: person)
    partner = Legion::Gaia::Mind::Partnership.new(store:, state:, context: state[:contexts].first)
    conversation = partner.thread(conversation_id: 'request')
    first = partner.prior(conversation:, content: request).last
    second = partner.prior(conversation:, content: 'Show me the saved Additional card.').last
    turn = { requested_goal_id: second[:id], relevant_ids: [second[:id]], concepts: [],
             work_revision: first.fetch(:work_revision) }
    current = partner.recalled(turn:, conversation:)
    expect(current[:artifacts]).not_to include(include(id: second[:id]))
    turn[:work_revision] = second.fetch(:work_revision)
    expect(partner.recalled(turn:, conversation:)[:artifacts]).to include(include(id: second[:id]))
  end

  it 'keeps work within the owner and exact project even when another project looks similar' do
    prepare('rehearsal', project: 'yard/A')
    restart
    ['yard/a', 'yard/A2', 'yard/A/../A', 'yard/A ', nil].each do |project|
      expect(ask(project:)).to be_empty
      expect(Array(inputs.last[:prior])).to be_empty
    end
    expect(ask(user: 'peer', project: 'yard/A')).to be_empty
    expect(ask(project: 'yard/A')).to contain_exactly(include(text: include(title)))
    expect(inputs.last[:prior]).to all(include(scope: 'project'))
  end

  it 'never adds titles to ordinary priors or treats a partial name as a complete match' do
    prepare('rehearsal')
    ['What should I check during rehearsal?', 'Show me the saved opening card.',
     'Show me the saved hall opening card-project.', 'Show me the saved hall opening card.txt.'].each do |text|
      expect(ask(text:)).to be_empty
      expect(Legion::JSON.dump(Array(inputs.last[:prior]))).not_to include(title)
    end
  end

  it 'does not spend more than the allowed references or goals to supply a title' do
    prepare('rehearsal')
    Legion::Settings.with_overlay(gaia: { learning: { context: { max_prior_goals: 0 } } }) do
      expect(ask).to be_empty
    end
    Legion::Settings.with_overlay(extensions: { agentic: { attention: { references: { max_references: 1 } } } }) do
      expect(ask).to be_empty
    end
  end
end
