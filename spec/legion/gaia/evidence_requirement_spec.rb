# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'source requirements for an owner’s goal' do
  include_context 'a verified GAIA partnership'

  let(:tool) { Legion::Extensions::Agentic::Executive::KNOWLEDGE_RETRIEVE }
  let(:requirement) { { source: 'venue and safety manuals', scope: 'item', references: %w[venue.md safety.md] } }
  let(:topic) { 'rehearsal' }
  let(:need) { 'For every rehearsal, I need a short checklist before the audience arrives.' }
  let(:question) { 'Which passages in the venue and safety manuals support each item?' }
  let(:human) { "#{need} #{question} Use venue.md and safety.md as the sources." }
  let(:updated) { human.sub('venue.md and safety.md', 'revised.md') }
  let(:withdrawal) { 'Forget my rehearsal checklist.' }
  let(:request) { 'Show me the full checklist you prepared for the rehearsal.' }
  let(:passages) do
    ['The rehearsal stage is clear before the audience enters.', 'The exit signs stay visible during rehearsal.']
  end
  let(:documents) do
    requirement[:references].each_with_index.map do |label, index|
      { id: index + 100, source_label: label, content: passages[index],
        document_id: (index + 1).to_s * 64, revision: (index + 3).to_s * 64 }
    end
  end
  let(:receipts) do
    documents.map { |row| row.except(:content).merge(digest: Digest::SHA256.hexdigest(row[:content])) }
  end
  let(:operator) { { identity: person, current: true } }
  let(:stages) { [] }
  let(:queries) { [] }
  let(:checks) { [] }
  let(:bodies) do
    ['Is the stage clear before the audience enters?', 'Are all exit signs visible throughout rehearsal?']
  end

  before do
    bind_host
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |messages:, **|
      expect(db.in_transaction?).to be(false)
      input = Legion::JSON.load(messages.last[:content])
      stages << (input[:stage] || 'human')
      { valid: true, data: answer(input:) }
    end
  end

  def bind_host(reader: method(:current), **)
    described_class.shutdown
    described_class.boot(agent_id: agent, research: method(:research), current_source: reader)
    expect(described_class.bootstrap_owner(identity: person)).to include(success: true)
  end

  def current(worker_id:, sources:, authorized_owner:, spans: nil, **)
    expect(db.in_transaction?).to be(false)
    expect(worker_id).to eq(agent)
    return false unless authorized_owner.call(identity: operator.fetch(:identity))

    checks << sources
    return false unless operator[:current] && sources.all? { |item| receipts.include?(item) }
    return true unless spans

    quotes = spans.map do |span|
      document = documents.find { |row| row[:id] == span[:id] }
      quote = document.fetch(:content).byteslice(span[:offset], span[:length])
      expect(Digest::SHA256.hexdigest(quote)).to eq(span[:digest])
      quote
    end
    yield quotes
    operator.fetch(:finish, true)
  end

  def research(worker_id:, names:, authorized_owner:, **)
    expect(db.in_transaction?).to be(false)
    expect(worker_id).to eq(agent)
    expect(names).to include(tool)
    return unless authorized_owner.call(identity: person)

    server = double('approved document tools')
    allow(server).to receive(:handle_json) do |body|
      expect(db.in_transaction?).to be(false)
      message = Legion::JSON.load(body)
      result = case message.fetch(:method)
               when 'tools/list' then { tools: [{ name: tool }] }
               when 'tools/call' then retrieve(params: message.fetch(:params))
               end
      Legion::JSON.dump({ jsonrpc: '2.0', id: message[:id], result: result })
    end
    server
  end

  def retrieve(params:, **)
    expect(params[:name]).to eq(tool)
    labels = params.fetch(:arguments).fetch(:source_labels)
    queries << labels
    data = { success: true, sources: documents.select { |source| labels.include?(source[:source_label]) } }
    { content: [{ type: 'text', text: Legion::JSON.dump(data) }] }
  end

  def answer(input:, **)
    case input[:stage]
    when 'plan'
      expect(input.dig(:need, :evidence_requirement)).to eq(requirement)
      { objective: 'Prepare a short rehearsal checklist for audience arrival.',
        benefit: 'The team can verify the rehearsal hall before admitting the audience.',
        steps: ['Identify the venue entrance condition.', 'Identify the safety condition.'],
        criteria: ['The checklist identifies a stage check.', 'The checklist covers the exit signs.'] }
    when 'research'
      return { action: 'done', question: '' } if input[:observation]

      expect(input.dig(:goal, :need, :evidence_requirement)).to eq(requirement)
      { action: tool, question: 'What must be checked before the audience enters the rehearsal?' }
    when 'work'
      expect(input.dig(:need, :evidence_requirement)).to eq(requirement)
      { title: 'Rehearsal checklist', body: bodies.join("\n"), source_quotes: passages }
    when 'verify'
      expect(input.dig(:need, :evidence_requirement)).to eq(requirement)
      expected = documents.map { |row| row.slice(:id, :source_label).merge(excerpt: row[:content]) }
      expect(input[:confirmed_sources]).to eq(expected)
      { passed: true, quotes: input.dig(:artifact, :body).lines.map(&:strip),
        reason: 'Both readiness checks include supporting citations.' }
    else interpret(input:)
    end
  end

  def interpret(input:, **)
    if input[:candidates]
      return { checks: input[:candidates].map { |row| { ref: row[:ref], supported: row[:evidence] == withdrawal } } }
    end

    turn = { domain: 'general', topic:, cues: %w[rehearsal audience], relevant_ids: [],
             preferences: [], signals: [], concepts: [] }
    if [human, updated].include?(input[:human])
      source = input[:human] == updated ? requirement.merge(references: ['revised.md']) : requirement
      turn[:concepts] << {
        kind: 'need', topic:, value: 'Audience arrival checklist for each rehearsal',
        action: 'assert', scope: 'standing', ref: '', cues: turn[:cues], source: 'explicit', confidence: 0.95,
        evidence: need, evidence_requirement: source.merge(evidence: question)
      }
    elsif input[:human] == withdrawal
      turn[:relevant_ids] = ['p1']
      turn[:concepts] << { kind: 'need', topic: '', value: '', action: 'forget', ref: 'p1', scope: 'standing',
                           cues: [], source: 'explicit', confidence: 0.99, evidence: withdrawal }
    elsif input[:human] == request
      turn[:relevant_ids] = %w[p1 p2]
      turn[:work_request] = { ref: 'p2', evidence: request }
    end
    turn
  end

  def goal
    report.fetch(:pursuits).first
  end

  def prepare_work
    submit(text: human)
    expect(IndividualityDemo.idle_tick[:status]).to eq(:planned)
    expect(IndividualityDemo.idle_tick[:status]).to eq(:drafted)
    expect(IndividualityDemo.idle_tick[:status]).to eq(:ready)
    expect(queries).to eq([requirement[:references]])
    expect(checks).to include(receipts)
    goal
  end

  def grant(text)
    described_class.approve_reference(identity: person, content: text,
                                      sha256: Digest::SHA256.hexdigest(text), approved: true).fetch(:document_id)
  end

  def action
    described_class.decide(identity: person, task: topic).fetch(:next_action)
  end

  it 'keeps explicit source names through restart and narrows matching without granting access' do
    submit(text: human)
    expect(report[:concepts].first).to include(evidence_requirement: requirement)
    expect(goal).to include(requires_evidence: true, verified: false)
    expect(action).to eq(:prepare_locally)
    bind_host
    expect(report[:concepts].first).to include(evidence_requirement: requirement)
    grant('Rehearsal notes for managing the audience.')
    expect(action).to eq(:prepare_locally)
    id = grant('The venue.md guide applies to this hall. Private seating instructions.')
    expect(action).to eq(:review_reference)
    findings = described_class.reference_evidence(identity: person, goal_id: goal[:id])
    expect(findings[:matches]).to contain_exactly(include(document_id: id))
    described_class.revoke_reference!(identity: person, document_id: id)
    expect(action).to eq(:prepare_locally)
    expect(report).to include(observations: 1, preferences: {})
    expect(stages).to eq(['human'])
    expect(checks).to be_empty
  end

  it 'requires real owner authorization and current citations on later displays without another inference' do
    original = prepare_work
    body = original.dig(:artifact, :body)
    expect(body).to include(*bodies, *requirement[:references])
    expect(body).not_to include(*passages)
    snapshot = Legion::Data::Model::Local::Gaia::Mind.on(database: db).select_map(:snapshot).join
    expect(snapshot).not_to include(*passages, question, need)
    stages.clear
    bind_host
    expect(goal).to include(verified: true, artifact: original[:artifact])
    expect(described_class.goal_review(identity: 'foreign', goal_id: original[:id])).to include(reason: :not_found)

    operator[:current] = false
    expect(goal).to include(verified: false, source_status: 'withheld')
    expect(goal).not_to have_key(:artifact)
    expect(described_class.decide(identity: person, task: topic)).not_to have_key(:research)
    review = described_class.goal_review(identity: person, goal_id: original[:id])
    expect(review).to include(research_withheld: true, research_status: 'withheld')
    expect(review[:steps].flat_map { |step| step[:turns] }).to be_empty
    expect(Legion::JSON.dump(review)).not_to include(*passages)

    operator[:current] = true
    operator[:identity] = 'foreign'
    checks.clear
    expect(goal).not_to have_key(:artifact)
    operator[:identity] = person
    db.transaction { expect(goal).not_to have_key(:artifact) }
    bind_host(reader: nil)
    expect(goal).not_to have_key(:artifact)
    bind_host(reader: ->(**) { true })
    expect(goal).not_to have_key(:artifact)
    expect(checks).to be_empty
    bind_host
    expect(goal).to include(verified: true, artifact: original[:artifact])
    expect(stages).to be_empty
    expect(report[:observations]).to eq(1)
  end

  it 'retains the original removal target when the same need is restated with another document' do
    submit(text: human)
    target = report[:concepts].first.fetch(:id)
    submit(text: withdrawal)
    expect(goal).to include(paused: true)
    bind_host
    submit(text: updated, thread: 'another')
    expect(report[:concepts]).to contain_exactly(include(id: target, forget_pending: true,
                                                         evidence_requirement: requirement))
    expect(goal).to include(paused: true)
    bind_host
    removal = described_class.record_concept_feedback(identity: person, concept_id: target, outcome: 'forgotten',
                                                      confirm: true, evidence_id: 'confirmed')
    expect(removal).to include(recorded: true)
    expect(report).to include(concepts: [], pursuits: [])
    expect(checks).to be_empty
  end

  it 'looks for the confirmed phrase when no particular filename was established' do
    requirement[:references] = []
    submit(text: human)
    expect(goal[:requires_evidence]).to be(true)
    grant('Rehearsal notes about the audience.')
    expect(action).to eq(:prepare_locally)
    grant('The venue and safety manuals describe independent readiness checks.')
    expect(action).to eq(:review_reference)
  end

  it 'leaves unrelated turns alone and refuses a delayed proposal if access ends before delivery' do
    original = prepare_work
    checks.clear
    submit(text: 'What should we have for lunch?', id: 'other')
    expect(Legion::JSON.dump(advice(id: 'other'))).not_to include(original[:artifact][:title])
    expect(checks).to be_empty

    submit(text: request, id: 'answer')
    offer = advice(id: 'answer')
    expect(offer[:partner_context_items]).to include(include(kind: 'artifact', text: include(*bodies)))
    scope = { identity: person, advisory_id: offer[:advisory_id], conversation_id: 'c',
              exchange_id: 'answer', context_key: 'global' }
    expect(described_class.advisory_current?(**scope)).to be(true)
    operator[:current] = false
    expect(described_class.advisory_current?(**scope)).to be(false)
    expect(Array(advice(id: 'answer')[:partner_context_items])).not_to include(include(kind: 'artifact'))
  end

  it 'blocks a required draft when the host has no source verifier' do
    bind_host(reader: nil)
    submit(text: human)
    expect(IndividualityDemo.idle_tick[:status]).to eq(:planned)
    IndividualityDemo.idle_tick
    expect(goal).to include(requires_evidence: true, verified: false, status: 'blocked')
    expect(goal).not_to have_key(:artifact)
    expect(goal).not_to have_key(:source_status)
    expect(stages).not_to include('work', 'verify')
  end

  it 'withholds excerpts and does not verify when a source check loses access before returning' do
    submit(text: human)
    expect(IndividualityDemo.idle_tick[:status]).to eq(:planned)
    expect(IndividualityDemo.idle_tick[:status]).to eq(:drafted)
    operator[:finish] = false
    IndividualityDemo.idle_tick
    expect(stages).not_to include('verify')
    expect(goal).not_to have_key(:artifact)
    expect(goal[:verified]).to be(false)
  end

  it 'allows an explicit retry only after an authorized stale result for the current draft' do
    original = prepare_work
    submit(text: request, id: 'pending')
    pending = advice(id: 'pending')
    proof = { identity: person, advisory_id: pending[:advisory_id], conversation_id: 'c',
              exchange_id: 'pending', context_key: 'global' }
    expect(described_class.advisory_current?(**proof)).to be(true)
    command = { identity: person, goal_id: original[:id], outcome: 'retry', evidence_id: 'refresh' }
    expect(described_class.record_goal_feedback(**command, stale_sources: receipts)).to include(recorded: false)
    operator[:identity] = 'foreign'
    expect(described_class.record_goal_feedback(**command)).to include(recorded: false)
    operator.replace(identity: person, current: false)
    expect(goal).to include(source_status: 'withheld', next_action: :retry)
    expect(described_class.record_goal_feedback(**command)).to include(recorded: true)
    operator[:current] = true
    expect(described_class.advisory_current?(**proof)).to be(false)
    expect(described_class.record_goal_feedback(**command)).to include(recorded: false, reason: :duplicate)
    bind_host
    expect(goal).to include(stage: 'plan', status: 'active', requires_evidence: true)
    expect(goal[:id]).not_to eq(original[:id])
    expect(goal).not_to have_key(:artifact)
    expect(report[:observations]).to eq(2)
  end
end
