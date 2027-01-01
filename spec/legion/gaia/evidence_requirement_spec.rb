# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'source requirements for an owner’s goal' do
  include_context 'a verified GAIA partnership'

  let(:tool) { Legion::Extensions::Agentic::Executive::KNOWLEDGE_RETRIEVE }
  let(:advertised) { [tool] }
  let(:requirement) { { source: 'venue and safety manuals', scope: 'item', references: %w[venue.md safety.md] } }
  let(:topic) { 'rehearsal' }
  let(:need) { 'For every rehearsal, I need a short checklist before the audience arrives.' }
  let(:question) { 'Which passages in the venue and safety manuals support each item?' }
  let(:human) { "#{need} #{question} Use venue.md and safety.md as the sources." }
  let(:updated) { human.sub('venue.md and safety.md', 'revised.md') }
  let(:withdrawal) { 'Forget my rehearsal checklist.' }
  let(:request) { 'Show me the full checklist you prepared for the rehearsal.' }
  let(:draft_title) { 'Rehearsal checklist' }
  let(:rating) { 'The rehearsal checklist was helpful when I checked the stage.' }
  let(:work_ref) { 'p2' }
  let(:requests) { [] }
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
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      expect(db.in_transaction?).to be(false)
      input = Legion::JSON.load(messages.last.fetch(:content))
      stages << 'human'
      narration(text: Legion::JSON.dump(answer(input:)))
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
    yield operator.fetch(:quotes, quotes)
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
               when 'tools/list' then { tools: advertised.map { |name| { name: } } }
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
      { title: draft_title, body: bodies.join("\n"), source_quotes: passages }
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
    return candidate_checks(input:) if input[:candidates]

    requests << input
    turn = { domain: 'general', topic:, cues: %w[rehearsal audience], relevant_ids: [],
             preferences: [], signals: [], concepts: [] }
    case input[:human]
    when human, updated then source_turn(input:, turn:)
    when withdrawal then withdrawal_turn(turn:)
    when rating
      link_rating(input:, turn:)
      turn[:direction] = { check: '', countercheck: '', evidence: '', ref: '' }
    when request
      turn[:relevant_ids] = %w[p1 p2]
      turn[:work_request] = { ref: work_ref, evidence: request }
    end
    turn
  end

  def source_turn(input:, turn:)
    source = input[:human] == updated ? requirement.merge(references: ['revised.md']) : requirement
    coverage = { 'item' => 'each_item', 'work' => 'whole_work', 'none' => 'none' }.fetch(source.fetch(:scope))
    turn[:concepts] << {
      kind: 'need', topic:, value: 'Audience arrival checklist for each rehearsal',
      action: 'assert', scope: 'standing', ref: '', cues: turn[:cues], source: 'explicit', confidence: 0.95,
      evidence: need, evidence_requirement: { source_phrase: source.fetch(:source), coverage: coverage,
                                              references: source.fetch(:references), evidence: question },
      review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: []
    }
    turn[:direction] = { check: '', countercheck: '', evidence: '', ref: '' }
  end

  def withdrawal_turn(turn:)
    turn[:relevant_ids] = ['p1']
    turn[:concepts] << { kind: 'need', topic: '', value: '', action: 'forget', ref: 'p1', scope: 'standing',
                         cues: [], source: 'explicit', confidence: 0.99, evidence: withdrawal,
                         evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
                         review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
    turn[:direction] = { check: '', countercheck: '', evidence: '', ref: '' }
  end

  def candidate_checks(input:)
    votes = input[:candidates].map do |row|
      { ref: row[:ref], supported: [withdrawal, rating].include?(row[:evidence]) }
    end
    { checks: votes }
  end

  def link_rating(input:, turn:)
    ref = input[:prior].find { |row| row[:kind] == 'goal' }.fetch(:ref)
    turn[:relevant_ids] = [ref]
    turn[:concepts] << { kind: 'goal', topic: '', value: '', action: 'helpful', ref:, scope: 'standing',
                         cues: [], source: 'explicit', confidence: 0.99, evidence: rating,
                         evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
                         review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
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

  def acknowledge_work(habit: nil)
    submit(text: request, id: 'offer')
    proposal = advice(id: 'offer')
    artifact = proposal.fetch(:partner_context_items).find { |row| row[:kind] == 'artifact' }
    applied = { delivery_status: :returned, conversation_id: 'c', exchange_id: 'offer',
                response_id: 'offline-receipt', adjustment_ids: [artifact.fetch(:id)],
                context_key: proposal[:selected].fetch(:context_key) }
    if habit
      prompt = proposal[:selected][:adjustments].find { |row| row[:field] == :system_prompt }
      applied[:adjustment_ids] << prompt.fetch(:adjustment_id)
      applied[:behavioral_synapse_ids] = [habit.fetch(:id)]
    end
    described_class.record_response_applied(advisory_id: proposal[:advisory_id], identity: person, applied:) do
      artifact.fetch(:text)
    end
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
    expect(goal).not_to have_key(:requires_review)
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
    expect(review[:steps].filter_map { |step| step[:calls] }).to be_empty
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

  %w[helpful unhelpful].each do |outcome|
    it "requires a current source batch for a direct #{outcome} rating" do
      prepared = prepare_work
      command = { identity: person, goal_id: prepared[:id], outcome:, evidence_id: 'direct' }
      bind_host(reader: nil)
      expect(described_class.record_goal_feedback(**command)).to include(recorded: false, reason: :missing_evidence)
      bind_host
      operator[:current] = false
      expect(described_class.record_goal_feedback(**command, current_sources: receipts)).to include(recorded: false)
      operator.replace(identity: 'foreign', current: true)
      expect(described_class.record_goal_feedback(**command)).to include(recorded: false)
      expect(goal[:status]).to eq('ready')
      operator[:identity] = person
      expect(described_class.record_goal_feedback(**command)).to include(recorded: true)
      expect(described_class.record_goal_feedback(**command)).to include(recorded: false, reason: :duplicate)
      expect(report[:observations]).to eq(1)
    end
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

  it 'preserves a linked rating of an earlier delivery without an explicit checklist requirement' do
    prepare_work
    acknowledge_work
    operator[:current] = false
    checks.clear
    submit(text: rating, in_reply_to: 'offline-receipt')
    expect(checks).to be_empty
    expect(goal).to include(outcome: 'helpful', source_status: 'withheld')
  end

  context 'when the human requests exact passages alongside individual checklist items' do
    let(:question) { 'Quote a passage from venue.md or safety.md beside every check. Use both manuals.' }
    let(:human) { "#{need} #{question}" }
    let(:requirement) do
      { source: 'venue.md or safety.md', references: %w[venue.md safety.md], scope: 'item', display: 'verbatim' }
    end
    let(:conditions) { ['The stage is clear when checked.', 'The exit signs are unobstructed.'] }

    def interpret(input:, **)
      return super unless input[:human] == human

      if input[:candidates]
        ref = input.fetch(:coverage_ref)
        return { coverage: operator.fetch(:coverage, 'quoted_each_item'), checks: [{ ref:, supported: true }] }
      end
      result = super
      item = result.fetch(:concepts).first
      item[:evidence_requirement] = { source_phrase: '', coverage: 'quoted_each_item',
                                      references: requirement[:references], evidence: question }
      item[:deliverable_requirement] = [{ format: 'checklist', criteria: [], evidence: need }]
      result
    end

    def answer(input:, **)
      result = super
      case input[:stage]
      when 'work'
        items = bodies.each_with_index.map do |check, idx|
          { check:, pass_condition: conditions[idx], source_quote: passages[idx] }
        end
        { title: draft_title, items: }
      when 'verify'
        rows = passages.map do |source_quote|
          { source_quote:, check: 'supported', pass_condition: 'supported', implications: 'none' }
        end
        result.merge(quotes: bodies, item_reviews: rows)
      else result
      end
    end

    it 'rechecks each span after restart and includes it only in the requested answer' do
      original = prepare_work
      expect(original[:artifact][:body]).not_to include(*passages)
      bind_host
      submit(text: request, id: 'requested')
      result = advice(id: 'requested')
      display = result.fetch(:partner_context_items).find { |row| row[:kind] == 'artifact' }
      rows = display.fetch(:text).lines.drop(1)
      expect(rows.size).to eq(passages.size)
      passages.each_with_index do |quote, index|
        expect(rows[index]).to include(bodies[index], requirement[:references][index], quote)
      end
      view = described_class.goal_review(identity: person, goal_id: original[:id])
      expect(Legion::JSON.dump(view)).not_to include(*passages)
      snapshot = Legion::Data::Model::Local::Gaia::Mind.on(database: db).select_map(:snapshot).join
      expect(snapshot).not_to include(*passages)
      expect(goal[:artifact]).to eq(original[:artifact])
    end

    it 'discards the pending display if authorization ends after the passage check' do
      prepare_work
      submit(text: request, id: 'pending')
      operator[:finish] = false
      expect(Array(advice(id: 'pending')[:partner_context_items])).not_to include(include(kind: 'artifact'))
      expect(goal).not_to have_key(:artifact)
    end

    it 'withholds the work when review confirms only a request for labels' do
      operator[:coverage] = 'each_item'
      submit(text: human)
      expect(report[:pursuits]).to be_empty
      expect(queries).to be_empty
    end
  end

  context 'when the draft has a numerical bound but no requested format' do
    let(:bodies) { ['Is the stage clearance ≥ 95% before the audience enters?', super().last] }

    [true, false].each do |current|
      it "checks the cited limit before a linked vote with current access set to #{current}" do
        passages[0] = 'The stage clearance must be ≥ 95% before the audience enters.'
        expect(prepare_work).not_to have_key(:deliverable)
        acknowledge_work
        bind_host
        operator[:current] = current
        checks.clear
        submit(text: rating, in_reply_to: 'offline-receipt')
        expect(checks).to eq([receipts])
        expect(goal[:outcome]).to eq(current ? 'helpful' : nil)
      end
    end

    it 'withholds an unsupported legacy limit and offers one retry without assigning a format' do
      verifier = Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::ChecklistEvidence
      allow(verifier).to receive(:supported?).and_return(true)
      id = prepare_work.fetch(:id)
      acknowledge_work
      allow(verifier).to receive(:supported?).and_call_original
      bind_host
      lookup = { identity: person, goal_id: id }
      review = described_class.goal_review(**lookup).fetch(:goal)
      expect(review).to include(verified: false, review_status: 'withheld', reason: :unsupported_details,
                                next_action: :retry)
      expect(review.keys).not_to include(:artifact, :deliverable)
      submit(text: rating, in_reply_to: 'offline-receipt')
      expect(goal[:outcome]).to be_nil
      request = lookup.merge(outcome: 'retry', evidence_id: 'unsupported-bound')
      expect(described_class.record_goal_feedback(**request)).to include(recorded: true)
      expect(described_class.record_goal_feedback(**request)).to include(recorded: false, reason: :duplicate)
    end
  end

  context 'when a verified draft and its plan have different names' do
    let(:draft_title) { 'Hall opening card' }
    let(:request) { 'Show me the saved HALL OPENING CARD.' }

    before do
      prepare_work
      bind_host
      checks.clear
      requests.clear
    end

    def ask_by_title
      submit(text: request, thread: 'return', id: 'card')
      Array(advice(thread: 'return', id: 'card')[:partner_context_items])
    end

    it 'identifies the current version in a new conversation and checks its sources again before use' do
      items = ask_by_title
      prior = requests.fetch(0).fetch(:prior)
      expect(prior).to contain_exactly(include(kind: 'need', ref: 'p1'),
                                       include(kind: 'goal', ref: 'p2', value: draft_title))
      expect(Legion::JSON.dump(prior)).not_to include(*bodies, *requirement[:references], 'work_revision')
      expect(checks).to eq([receipts, receipts])
      expect(items).to include(include(kind: 'artifact',
                                       text: include(draft_title, *bodies,
                                                     *requirement[:references])))
      operator[:current] = false
      refreshed = advice(thread: 'return', id: 'card')
      expect(Array(refreshed[:partner_context_items])).not_to include(include(kind: 'artifact'))
    end

    it 'withholds the title itself when the original documents have changed' do
      operator[:current] = false
      expect(ask_by_title).not_to include(include(kind: 'artifact'))
      expect(checks).to eq([receipts])
      expect(Array(requests.fetch(0)[:prior])).to be_empty
    end

    it 'does not disclose the title to a different document owner' do
      operator[:identity] = 'foreign'
      expect(ask_by_title).not_to include(include(kind: 'artifact'))
      expect(Array(requests.fetch(0)[:prior])).to be_empty
      expect(checks).to be_empty
    end

    it 'withholds held work even when the owner asks for it by name' do
      submit(text: withdrawal)
      expect(ask_by_title).not_to include(include(kind: 'artifact'))
      expect(Array(requests.last[:prior])).to be_empty
      expect(checks).to be_empty
    end

    context 'when the model nominates the need instead of its draft' do
      let(:work_ref) { 'p1' }

      it 'keeps a relevant concept separate from the selected product' do
        expect(ask_by_title).not_to include(include(kind: 'artifact'))
        expect(requests.fetch(0)[:prior]).to include(include(kind: 'goal', value: draft_title))
      end
    end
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

  context 'when the owner also requests a challenge to a specific claim' do
    let(:plexus) { Legion::Extensions::Agentic::Executive::PLEXUS_REVIEW }
    let(:advertised) { [tool, plexus] }
    let(:claim) { 'the rehearsal checklist guarantees safe audience arrival' }
    let(:constraint) { { kind: 'independent_challenge', claim: } }
    let(:challenge) { "Have Plexus independently challenge the claim that #{claim}." }
    let(:human) { "#{super()} #{challenge}" }
    let(:note) { 'The challenge identified an independent exit check beyond a clear stage.' }
    let(:discussion) { 'An exit can still be hidden behind a curtain.' }
    let(:reviews) { [] }

    before do
      # Simulate the optional extension being loaded. The actual work policy
      # and the host's per-operation tool list still apply.
      research = Legion::Extensions::Agentic::Executive::GoalManagement::Research
      allow(research).to receive(:bounded_review?).and_return(true)
    end

    def interpret(input:, **)
      return super unless input[:human] == human

      if input[:candidates]
        votes = input[:candidates].map do |item|
          expect(item).to include(group: 'concepts', purpose: 'independent_challenge', evidence: need)
          { ref: item[:ref], supported: operator.fetch(:accept, true) }
        end
        return { checks: votes }
      end
      turn = super
      turn.fetch(:concepts).first[:review_requirement] = constraint.merge(evidence: challenge)
      turn
    end

    def answer(input:, **)
      if input[:required_review]
        expect(input[:required_review]).to include(constraint)
        return { action: plexus, question: input[:required_review].fetch(:question) }
      end
      return { action: 'done', question: '' } if input[:purpose] == 'independent_check'

      result = super
      case input[:stage]
      when 'work'
        expect(input.fetch(:observation)).to include(tool: plexus, peer_support: 'unresolved')
        expect(Legion::JSON.dump(input[:observation])).not_to include(discussion)
        result.merge(body: "#{bodies.first} #{note}\n#{bodies.last}")
      when 'verify'
        expect(input.dig(:confirmed_review, :assessment)).to eq(operator.fetch(:assessment, 'agreement'))
        result.merge(quotes: bodies, challenge_quotes: [operator.fetch(:quote, note)])
      else result
      end
    end

    def retrieve(params:, **)
      return super unless params[:name] == plexus

      expect(queries.last).to eq(requirement[:references])
      asked = params.dig(:arguments, :question)
      expect(asked).to include(claim)
      reviews << asked
      operator[:while_reviewing]&.call
      seats = %w[first second]
      routes = operator.fetch(:models, %w[sample-engine-a sample-engine-a])
      dispatches = seats.each_with_index.map do |seat, index|
        { seat:, turn: index + 1, request_id: "call-#{index}", route: { model: routes[index] }.compact }
      end
      replies = [{ producer: 'first', content: 'Floor space only establishes access.' },
                 { producer: 'second', content: discussion }]
      data = { success: true, session_id: 'session', turns: 2, status: 'completed',
               outcome: operator.fetch(:assessment, 'agreement'),
               question: operator.fetch(:asked, asked), participants: seats, transcript: replies, dispatches: }
      { content: [{ type: 'text', text: Legion::JSON.dump(data) }] }
    end

    context 'when reviewed corrections qualify one existing need' do
      let(:source_question) { 'Which passages in the venue and safety manuals support each rehearsal checklist item?' }
      let(:sources) { "#{source_question} Use venue.md and safety.md as the sources." }
      let(:criteria) { ['State what counts as a clear stage', 'Describe the exit sign test'] }
      let(:other_need) { need.sub('rehearsal', 'concert') }
      let(:two_changes) { "#{sources} #{amendment.gsub('rehearsal', 'concert')}" }
      let(:format_request) { "Make the rehearsal work a checklist. #{criteria.join('. ')}." }
      let(:amendment) { "#{challenge} #{format_request}" }
      let(:product) { { format: 'checklist', criteria: } }
      let(:draft_title) { 'Hall opening card' }
      let(:request) { 'Show me the saved Hall opening card.' }
      let(:conditions) do
        ['The stage is free of obstructions before admission.', 'Every exit sign is unobstructed during rehearsal.']
      end

      def interpret(input:, **)
        text = input[:human]
        return super unless [need, other_need, sources, amendment, two_changes].include?(text)

        if input[:candidates]
          votes = input[:candidates].map do |item|
            expect(item).to include(group: 'concepts', proposal: include(kind: 'need', action: 'correct'))
            { ref: item[:ref], supported: text == sources || operator.fetch(:accept_product, true) }
          end
          return { checks: votes }
        end

        pending = { kind: 'need', topic: '', value: '', action: 'correct', scope: 'standing', ref: 'p1',
                    cues: [], source: 'explicit', confidence: 0.95, evidence: '',
                    evidence_requirement: { source_phrase: '', coverage: 'none', references: [], evidence: '' },
                    review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
        rows = if [need, other_need].include?(text)
                 subject = text == need ? topic : 'concert'
                 [pending.merge(topic: subject, value: "Audience arrival checklist for each #{subject}",
                                action: 'assert', ref: '', cues: [subject, 'audience'], evidence: text)]
               else
                 corrections(input:, pending:)
               end
        refs = rows.filter_map { |row| row[:ref] unless row[:ref].empty? }
        { domain: 'general', topic: '', cues: [], preferences: [], signals: [], relevant_ids: refs, concepts: rows,
          direction: { check: '', countercheck: '', evidence: '', ref: '' } }
      end

      def corrections(input:, pending:)
        text = input[:human]
        needs = input[:prior].select { |row| row[:kind] == 'need' }.to_h { |row| [row[:topic], row[:ref]] }
        rows = []
        source_requirement = { source_phrase: requirement.fetch(:source), coverage: 'each_item',
                               references: requirement.fetch(:references), evidence: source_question }
        if text.include?(sources)
          rows << pending.merge(ref: needs.fetch(topic), evidence: source_question,
                                evidence_requirement: source_requirement)
        end
        return rows if text == sources

        name = text == two_changes ? 'concert' : topic
        check = challenge.sub(topic, name)
        rows << pending.merge(ref: needs.fetch(name), evidence: check,
                              review_requirement: constraint.merge(claim: claim.sub(topic, name), evidence: check),
                              deliverable_requirement: [product.merge(evidence: format_request.sub(topic, name))])
      end

      def answer(input:, **)
        result = super
        return result unless %w[plan work verify].include?(input[:stage])

        expect(input).to include(approach: product[:format], need: include(deliverable_requirement: product,
                                                                           review_requirement: constraint,
                                                                           evidence_requirement: requirement))
        case input[:stage]
        when 'work'
          quotes = result.fetch(:source_quotes)
          items = [
            { check: bodies.first, pass_condition: conditions.first,
              source_quote: operator.fetch(:quote_one, quotes.first) },
            { check: bodies.last, pass_condition: "#{conditions.last} #{note}", source_quote: quotes.last }
          ]
          { title: result.fetch(:title), items: }
        when 'verify'
          rows = input.fetch(:confirmed_sources).map do |source|
            { source_quote: source.fetch(:excerpt), check: 'supported', pass_condition: 'supported',
              implications: 'none' }
          end
          rows.last[:implications] = operator.fetch(:implications, 'supported')
          result.merge(deliverable_quotes: operator.fetch(:conditions, conditions), item_reviews: rows)
        else result
        end
      end

      def qualify
        submit(text: need)
        submit(text: sources)
        expect(goal).to include(requires_evidence: true)
        expect(goal).not_to have_key(:deliverable)
        submit(text: amendment)
        expect(report[:preferences]).to be_empty
        expect(report[:concepts].size).to eq(1)
      end

      it 'keeps the sources, challenge and checklist together without learning a general style' do
        qualify
        expect(report[:concepts].first).to include(deliverable_requirement: product,
                                                   evidence_requirement: requirement, review_requirement: constraint)
        bind_host
        expect(Array.new(3) { IndividualityDemo.idle_tick[:status] }).to eq(%i[planned drafted ready])
        expect(queries).to eq([requirement[:references]])
        expect(reviews.size).to eq(1)
        bind_host
        item = goal
        flags = { deliverable: 'checklist', requires_review: true, requires_evidence: true, verified: true }
        expect(item).to include(flags.merge(approach: 'checklist'))
        view = described_class.goal_review(identity: person, goal_id: item[:id])
        expect(view[:goal]).to include(flags)
        expect(view[:goal]).not_to have_key(:deliverable_requirement)
        body = item.dig(:artifact, :body)
        expect(body.lines.grep(/^- \[ \]/).size).to eq(2)
        expect(body).to include(*conditions, *requirement[:references], note)
        expect(body.lines.last.strip).to eq('[Plexus · agreement · same model ID]')
        submit(text: request, id: 'product')
        expect(advice(id: 'product')[:partner_context_items])
          .to include(include(kind: 'artifact', text: "#{draft_title}\n#{body}"))
        expect(report[:preferences]).to be_empty
        expect(report[:observations]).to eq(4)
      end

      def prepare_checklist
        qualify
        expect(Array.new(3) { IndividualityDemo.idle_tick[:status] }).to eq(%i[planned drafted ready])
        goal.fetch(:id)
      end

      it 'shows permitted calls after a citation failure while withholding the findings and draft' do
        operator[:quote_one] = 'There is a balcony entrance behind the stage.'
        qualify
        2.times { IndividualityDemo.idle_tick }
        id = goal.fetch(:id)
        stages.clear
        bind_host
        lookup = { identity: person, goal_id: id }
        full = described_class.goal_review(**lookup)
        expect(full).to include(research_status: 'withheld', research_withheld: true)
        expect(full[:goal]).to include(status: 'blocked', verified: false, reason: :invalid_citation)
        expect(full[:steps].flat_map { |step| step[:turns] }).to be_empty
        work = full[:steps].find { |step| step[:stage] == 'work' }
        expect(work).to include(status: 'blocked')
        expect(work.fetch(:calls).map { |item| item[:tool] }).to eq([tool, plexus])
        work[:calls].each_with_index do |call, i|
          expect(call[:id]).to match(/\A[0-9a-f]{64}\z/)
          expect(call).to eq(id: call[:id], tool: [tool, plexus][i], attempt: 1, round: i + 1, status: 'observed',
                             outcome: 'blocked')
        end
        expect(described_class.goal_review(**lookup, stage: 'work')[:steps]).to eq([work])
        expect(described_class.goal_review(**lookup, stage: 'verify')[:steps].first).not_to have_key(:calls)
        expect(Legion::JSON.dump(full)).not_to include(operator[:quote_one], discussion, note, *passages)
        policy = { agentic: { executive: { goal_management: { research: { tools: { plexus: false } } } } } }
        Legion::Settings.with_overlay(extensions: policy) do
          partial = described_class.goal_review(**lookup, stage: 'work')
          expect(partial[:steps].first[:calls]).to eq([work[:calls].first])
        end
        command = lookup.merge(outcome: 'retry', evidence_id: 'redo')
        expect(described_class.record_goal_feedback(**command)).to include(recorded: true)
        expect(described_class.goal_review(**lookup)).to include(reason: :not_found)
        expect(goal[:id]).not_to eq(id)
        expect(stages).to be_empty
      end

      it 'requires the exact authenticated spans and completed permission checks after restart' do
        id = prepare_checklist
        bind_host
        stages.clear
        checks.clear
        expect(goal).to include(verified: true, artifact: include(body: include(*conditions)))
        expect(checks).to eq([receipts])
        operator[:quotes] = passages.reverse
        expect(goal).to include(verified: false, source_status: 'withheld')
        expect(goal.keys).not_to include(:artifact, :next_action)
        command = { identity: person, goal_id: id, outcome: 'retry', evidence_id: 'retry-invalid' }
        expect(described_class.record_goal_feedback(**command)).to include(recorded: false)
        operator.delete(:quotes)
        operator[:finish] = false
        expect(goal.keys).not_to include(:artifact, :next_action)
        expect(described_class.record_goal_feedback(**command)).to include(recorded: false)
        operator[:finish] = true
        expect(goal[:verified]).to be(true)
        expect(stages).to be_empty
      end

      [true, false].each do |current|
        it "checks the delivered checklist before accepting a linked rating when access is #{current}" do
          prepare_checklist
          acknowledge_work
          bind_host
          operator[:current] = current
          checks.clear
          submit(text: rating, in_reply_to: 'other-response')
          expect(checks).to be_empty
          submit(text: rating, in_reply_to: 'offline-receipt')
          expect(checks).to eq([receipts])
          expect(goal[:outcome]).to eq(current ? 'helpful' : nil)
        end
      end

      def tone_habit
        Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
        Legion::Gaia::BehavioralSynapse.crystallize(identity: person, domain: 'tone', directive: 'Be direct',
                                                    origin: 'explicit')
      end

      def tone_present?(conversation: 'c')
        Legion::Gaia::PartnerModel.build(identity: person, conversation_id: conversation, context_key: 'global')
                                  .any? { |entry| entry[:type] == :synapse && entry[:domain] == 'tone' }
      end

      it 'leaves the delivery open for a specific work rating after an ambiguous rejection' do
        prepare_checklist
        acknowledge_work(habit: tone_habit)
        submit(text: 'That was not helpful.', in_reply_to: 'offline-receipt')
        expect(goal[:outcome]).to be_nil
        expect(tone_present?).to be(true)
        bind_host
        submit(text: rating, in_reply_to: 'offline-receipt')
        expect(goal[:outcome]).to eq('helpful')
        expect(tone_present?).to be(true)
      end

      context 'with a saved checklist that predates operational detail checks' do
        let(:delivered_habit) { nil }
        let(:restore_permission) { true }
        let(:conditions) { ['The stage is cleared within 45 seconds.', super().last] }
        let(:verifier) { Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::ChecklistEvidence }

        before do
          # Simulate the earlier decision only. Exercise the actual verifier
          # and the host's current source grant on every subsequent read.
          allow(verifier).to receive(:supported?).and_return(true)
          @prior_id = prepare_checklist
          acknowledge_work(habit: delivered_habit)
          allow(verifier).to receive(:supported?).and_call_original
          operator[:current] = restore_permission
          bind_host
          stages.clear
          checks.clear
        end

        context 'when a habit accompanied the withheld work' do
          let(:delivered_habit) { tone_habit }

          it 'does not infer a tone correction from a label alone or a correction without its domain' do
            submit(text: 'That was not helpful.', in_reply_to: 'offline-receipt', domain: 'tone')
            expect(tone_present?).to be(true)
            expect(Legion::Gaia::ResponseAttribution.status_for(identity: person)).to include(pending: 1)
            submit(text: 'Actually, check the exit signs.', in_reply_to: 'offline-receipt',
                   corrected_constraint: 'Check the exit signs')
            bind_host
            expect(tone_present?).to be(true)
            expect(goal[:outcome]).to be_nil
          end

          it 'keeps the habit across restart until a correction identifies its domain' do
            expect(tone_present?).to be(true)
            submit(text: 'That was not helpful.', in_reply_to: 'offline-receipt')
            expect(Legion::Gaia::ResponseAttribution.status_for(identity: person)).to include(pending: 1, completed: 0)
            expect(tone_present?).to be(true)
            expect(goal[:outcome]).to be_nil
            bind_host
            expect(tone_present?).to be(true)
            submit(text: 'Actually, be more direct.', in_reply_to: 'offline-receipt', domain: 'tone',
                   corrected_constraint: 'Be more direct')
            expect(tone_present?).to be(false)
            expect(tone_present?(conversation: 'other')).to be(true)
            expect(goal).to include(verified: false, reason: 'unsupported_details')
          end
        end

        def stored_context
          owner_store = Legion::Gaia::Mind::Store.new(database: db, agent_id: agent)
          owner_store.read(identity: person).fetch(:contexts).find { |row| row[:key] == 'global' }
        end

        it 'retains only a digest for the failed check and leaves later owner reads free of writes' do
          saved = stored_context
          expect(saved.fetch(:excluded_source_checks)).to contain_exactly(a_string_matching(/\A[a-f0-9]{64}\z/))
          expect(goal).to include(verified: false, reason: 'unsupported_details')
          expect(described_class.goal_review(identity: person, goal_id: @prior_id)).to include(research_withheld: true)
          expect(stored_context).to eq(saved)
          expect(stages).to be_empty

          operator[:current] = false
          bind_host
          expect(stored_context[:excluded_source_checks]).to eq(saved[:excluded_source_checks])
        end

        it 'can restore the same attempt on positive verification without writing over its audit records' do
          saved = stored_context
          expect(saved.fetch(:excluded_source_checks).size).to eq(1)
          allow(verifier).to receive(:supported?).and_return(true)
          bind_host
          expect(stored_context).not_to have_key(:excluded_source_checks)
          expect(stored_context[:pursuit]).to eq(saved[:pursuit])
          expect(goal).to include(verified: true)
        end

        context 'when the passages cannot be confirmed at restoration' do
          let(:restore_permission) { false }

          it 'leaves the original history intact and does not turn missing access into a rejection' do
            saved = stored_context
            expect(saved).not_to have_key(:excluded_source_checks)
            operator[:current] = true
            expect(goal).to include(verified: false, reason: 'unsupported_details')
            expect(stored_context).to eq(saved)
            bind_host
            expect(stored_context.fetch(:excluded_source_checks).size).to eq(1)
          end
        end

        it 'does not credit a withheld checklist when selecting work for an unrelated need after restart' do
          expect(goal).to include(verified: false, review_status: 'withheld', reason: 'unsupported_details')
          bind_host
          choices = []
          selector = Legion::Extensions::Agentic::Self
          allow(selector).to receive(:choose_initiative).and_wrap_original do |original, **arguments|
            original.call(**arguments).tap { |choice| choices << choice }
          end
          text = 'I need an orchard calendar for spring irrigation before the new season.'
          allow(self).to receive(:interpret).and_wrap_original do |original, input:, **arguments|
            next original.call(input: input, **arguments) unless input[:human] == text && !input[:candidates]

            { domain: 'general', topic: 'orchard', cues: ['orchard'], relevant_ids: [],
              preferences: [], signals: [], concepts: [
                { kind: 'need', action: 'assert', scope: 'standing', topic: 'orchard calendar',
                  value: 'Seasonal orchard calendar for spring irrigation', ref: '', cues: ['orchard'],
                  source: 'explicit', confidence: 0.99, evidence: text,
                  evidence_requirement: { source_phrase: '', coverage: 'none', references: [], evidence: '' },
                  review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
              ], direction: { check: '', countercheck: '', evidence: '', ref: '' } }
          end
          checks.clear
          submit(text: text, thread: 'orchard', id: 'orchard-need')
          chosen = choices.select { |choice| choice[:status] == :chosen }
          expect(chosen.size).to eq(1)
          expect(checks).to be_empty
          adopted = report[:pursuits].find { |item| item[:id] != @prior_id }
          expect(adopted).to include(status: 'active', approach: chosen.first[:approach])
          expect(chosen.first).to include(reason: :supported_need, outcome_ids: [])
          expect(chosen.first.fetch(:scores).map { |score| score.fetch(:technical).fetch(:successes) }).to all(eq(0))
        end

        it 'withholds unsupported conditions, rejects grades and allows one explicit replacement' do
          lookup = { identity: person, goal_id: @prior_id }
          item = goal
          expect(checks).to eq([receipts])
          expect(item).to include(verified: false, review_status: 'withheld', reason: 'unsupported_details',
                                  next_action: :retry)
          expect(item.keys).not_to include(:artifact, :review_basis, :research)
          review = described_class.goal_review(**lookup)
          expect(review.fetch(:goal)).to include(reason: :unsupported_details, next_action: :retry)
          expect(review[:research_withheld]).to be(true)
          expect(Legion::JSON.dump(review)).not_to include(*passages, conditions.first)
          expect(action).to eq(:retry)
          command = lookup.merge(evidence_id: 'withheld', outcome: 'retry')
          expect(described_class.record_goal_feedback(**command, outcome: 'helpful'))
            .to include(recorded: false, reason: :unsupported_details)
          expect(described_class.record_goal_feedback(**command)).to include(recorded: true)
          expect(described_class.record_goal_feedback(**command)).to include(recorded: false, reason: :duplicate)
          expect(goal[:id]).not_to eq(@prior_id)
          expect(goal).to include(status: 'active', stage: 'plan', requires_evidence: true, requires_review: true)
          expect(stages).to be_empty
          bind_host
          expect(stored_context).not_to have_key(:excluded_source_checks)
          expect(goal).to include(status: 'active', stage: 'plan')
        end

        it 'refuses an earlier linked rating and does not return the draft by name' do
          submit(text: rating, in_reply_to: 'offline-receipt')
          expect(checks).to eq([receipts])
          expect(goal[:outcome]).to be_nil
          submit(text: request, id: 'review')
          expect(Array(advice(id: 'review')[:partner_context_items])).not_to include(include(kind: 'artifact'))
          expect(Legion::JSON.dump(requests.last)).not_to include(conditions.first, *passages)
        end

        it 'gives withdrawal and current permissions precedence over replacement' do
          command = { identity: person, goal_id: @prior_id, outcome: 'retry', evidence_id: 'retry-held' }
          operator[:identity] = 'foreign'
          expect(goal.keys).not_to include(:artifact, :next_action)
          response = described_class.record_goal_feedback(**command, unsupported_sources: receipts)
          expect(response).to include(recorded: false)
          operator[:identity] = person
          policy = { agentic: { executive: { goal_management: { research: { tools: { plexus: false } } } } } }
          Legion::Settings.with_overlay(extensions: policy) do
            expect(goal.keys).not_to include(:artifact, :next_action)
            expect(described_class.record_goal_feedback(**command)).to include(recorded: false)
          end
          submit(text: withdrawal)
          bind_host
          checks.clear
          expect(goal).to include(paused: true)
          expect(goal.keys).not_to include(:artifact, :next_action)
          expect(described_class.record_goal_feedback(**command)).to include(recorded: false)
          expect(checks).to be_empty
        end
      end

      it 'does not combine corrections to two different needs in the same input' do
        submit(text: need)
        submit(text: other_need)
        submit(text: two_changes)
        bind_host
        tasks = report[:concepts].to_h { |row| [row[:topic], row] }
        expect(tasks.keys).to contain_exactly('rehearsal', 'concert')
        rehearsal = tasks.fetch('rehearsal')
        expect(rehearsal).to include(evidence_requirement: requirement)
        expect(rehearsal.keys).not_to include(:deliverable_requirement, :review_requirement)
        concert = tasks.fetch('concert')
        expect(concert).to include(deliverable_requirement: product,
                                   review_requirement: constraint.merge(claim: claim.sub(topic, 'concert')))
        expect(concert).not_to have_key(:evidence_requirement)
        expect(report[:preferences]).to be_empty
      end

      it 'applies the linked work correction before dispatch even when ordinary learning is queued' do
        jobs = []
        runner = Legion::Extensions::Agentic::Learning::TurnJobs
        install_worker_principal
        allow(runner).to receive_messages(hosted?: true, available?: true)
        allow(runner).to receive(:submit) do |operation:, **|
          jobs << operation
          { success: true, status: :queued }
        end
        speak = lambda do |content|
          described_class.observe_turn(identity: person, conversation_id: 'same', exchange_id: SecureRandom.uuid,
                                       content:, event_key: Digest::SHA256.hexdigest(content))
        end
        Legion::Settings.with_overlay(gaia: { learning: { wait_for_interpretation: false } }) do
          expect(speak.call(need)).to include(interpretation_status: :queued)
          expect(jobs.shift.call).to include(success: true, status: :learned)
          expect(speak.call(sources)).to include(interpretation_status: :interpreted)
          expect(speak.call(amendment)).to include(interpretation_status: :interpreted)
          expect(jobs).to be_empty
          expect(goal).to include(deliverable: 'checklist', requires_evidence: true, requires_review: true)
          expect(speak.call('Is there a rehearsal this week?')).to include(interpretation_status: :queued)
        end
      end

      it 'keeps the prior source requirement if the later correction is declined' do
        operator[:accept_product] = false
        qualify
        bind_host
        expect(report[:concepts].first).to include(evidence_requirement: requirement)
        expect(report[:concepts].first.keys).not_to include(:deliverable_requirement, :review_requirement)
        expect(goal.keys).not_to include(:deliverable, :requires_review)
        expect(goal[:requires_evidence]).to be(true)
      end

      it 'withholds the checklist if a current passage fails to support a claimed consequence' do
        operator[:implications] = 'unsupported'
        qualify
        expect(Array.new(3) { IndividualityDemo.idle_tick[:status] }).to eq(%i[planned drafted replan])
        bind_host
        expect(goal).to include(verified: false, deliverable: 'checklist', requires_review: true,
                                requires_evidence: true)
        expect(goal).not_to have_key(:artifact)
      end

      it 'withholds a cited checklist if verification invents a passage supporting a condition' do
        operator[:conditions] = ['All checks ran successfully.', conditions.last]
        qualify
        expect(Array.new(3) { IndividualityDemo.idle_tick[:status] }).to eq(%i[planned drafted retry])
        bind_host
        expect(goal).to include(verified: false, deliverable: 'checklist')
        expect(goal).not_to have_key(:artifact)
        submit(text: request, id: 'unverified')
        expect(Array(advice(id: 'unverified')[:partner_context_items])).not_to include(include(kind: 'artifact'))
      end
    end

    it 'retains the exact challenge and its two current document citations through a restart' do
      prepared = prepare_work
      expect(prepared).to include(requires_review: true, verified: true)
      expect(report[:concepts].first).to include(review_requirement: constraint, evidence_requirement: requirement)
      expect(prepared.dig(:artifact, :body)).to include(note, *requirement[:references])
      expect(prepared.dig(:artifact, :body).lines.last.strip).to eq('[Plexus · agreement · same model ID]')
      lookup = { identity: person, goal_id: prepared[:id], stage: 'work' }
      original = described_class.goal_review(**lookup)
      expect(original.fetch(:goal)).to include(requires_review: true, requires_evidence: true)
      turns = original.fetch(:steps).first.fetch(:turns)
      expect(turns.map { |row| row[:tool] }).to eq([tool, plexus])
      review = Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::ResearchReview
      question = review.question(requirement: constraint)
      expect(reviews.first).to start_with(question)
      expect(reviews.first).to include(*passages, *requirement.fetch(:references))
      expect(turns.last).to include(status: 'observed', current_draft: true, assessment: 'agreement',
                                    same_model: true, question:, provided_to: ['work'])
      expect(Legion::JSON.dump(turns)).not_to include(*passages)
      expect(Legion::JSON.dump(original)).not_to include(discussion, 'call-0', 'sample-engine-a')
      expect(described_class.goal_review(**lookup, identity: 'other')).to include(reason: :not_found)
      expect(described_class.goal_review(**lookup, project: 'other')).to include(reason: :not_found)
      stages.clear
      bind_host
      expect(described_class.goal_review(**lookup)).to eq(original)
      expect(stages).to be_empty
      expect(reviews.size).to eq(1)
      expect(report[:observations]).to eq(1)
    end

    it 'does not infer distinct models from two seats' do
      operator[:models] = []
      prepared = prepare_work
      expect(prepared.dig(:artifact, :body).lines.last.strip).to eq('[Plexus · agreement · model IDs unavailable]')
      view = described_class.goal_review(identity: person, goal_id: prepared[:id], stage: 'work')
      expect(view.fetch(:steps).first.fetch(:turns).last).not_to have_key(:same_model)
    end

    it 'keeps a disagreement open for a separate check without asking Plexus to grade itself' do
      operator[:assessment] = 'disagreement'
      prepared = prepare_work
      expect(reviews.size).to eq(1)
      expect(prepared.dig(:artifact, :body).lines.last.strip).to eq('[Plexus · disagreement · same model ID]')
      expect(stages.count('research')).to eq(3)
      view = described_class.goal_review(identity: person, goal_id: prepared[:id], stage: 'work')
      expect(view.fetch(:steps).first.fetch(:turns).last).to include(assessment: 'disagreement')
      evidence = described_class.mind.dream_context(identity: person, context_key: 'global').fetch(:evidence)
      expect(evidence[:next_checks]).to include(include('different source'))
      expect(Legion::JSON.dump(evidence)).not_to include(discussion, 'call-0', 'sample-engine-a')
      expect(goal[:outcome]).to be_nil
    end

    it 'preserves the false comparison, then withholds work while the review policy is paused' do
      operator[:models] = %w[sample-engine-a sample-engine-b]
      prepared = prepare_work
      lookup = { identity: person, goal_id: prepared[:id] }
      work = described_class.goal_review(**lookup, stage: 'work')
      expect(work.fetch(:steps).first.fetch(:turns).last).to include(same_model: false)
      expect(prepared.dig(:artifact, :body).lines.last.strip).to eq('[Plexus · agreement · different model IDs]')
      submit(text: request, id: 'pending')
      pending = advice(id: 'pending')
      expect(pending[:partner_context_items]).to include(include(kind: 'artifact'))
      scope = { identity: person, advisory_id: pending[:advisory_id], conversation_id: 'c',
                exchange_id: 'pending', context_key: 'global' }
      expect(described_class.advisory_current?(**scope)).to be(true)
      stages.clear
      policy = { agentic: { executive: { goal_management: { research: { tools: { plexus: false } } } } } }
      Legion::Settings.with_overlay(extensions: policy) do
        expect(goal).to include(review_status: 'withheld', verified: false)
        expect(goal).not_to have_key(:artifact)
        expect(described_class.goal_review(**lookup)).to include(research_withheld: true)
        expect(described_class.advisory_current?(**scope)).to be(false)
      end
      expect(goal[:verified]).to be(true)
      expect(stages).to be_empty
      submit(text: withdrawal)
      bind_host
      expect(described_class.goal_review(**lookup)).to include(reason: :not_found)
      expect(described_class.advisory_current?(**scope)).to be(false)
    end

    it 'allows one manual replacement if the review can no longer accompany the draft and its sources remain current' do
      original = prepare_work
      epoch = described_class.dialogue_scope(identity: person)
      command = { identity: person, goal_id: original[:id], evidence_id: 'manual-retry', outcome: 'retry' }
      bytes = original.dig(:artifact, :body).bytesize - 1
      policy = { agentic: { executive: { goal_management: { prompt: { body_bytes: bytes } } } } }
      stages.clear
      Legion::Settings.with_overlay(extensions: policy) do
        expect(goal).to include(verified: false, review_status: 'withheld')
        expect(goal[:next_action].to_s).to eq('retry')
        expect(described_class.record_goal_feedback(**command, outcome: 'helpful')).to include(recorded: false)
        operator[:current] = false
        expect(goal).not_to have_key(:next_action)
        expect(described_class.record_goal_feedback(**command, current_sources: receipts)).to include(recorded: false)
        operator[:current] = true
        expect(described_class.record_goal_feedback(**command)).to include(recorded: true)
        expect(described_class.record_goal_feedback(**command)).to include(recorded: false, reason: :duplicate)
      end
      expect(described_class.dialogue_scope(identity: person)).not_to eq(epoch)
      expect(goal).to include(status: 'active', stage: 'plan', requires_evidence: true, requires_review: true)
      expect(goal[:id]).not_to eq(original[:id])
      expect(stages).to be_empty
    end

    it 'blocks an answer to a different question without committing a draft' do
      operator[:asked] = 'Can we switch to a later start?'
      submit(text: human)
      2.times { IndividualityDemo.idle_tick }
      expect(goal).to include(status: 'blocked', requires_review: true, verified: false)
      view = described_class.goal_review(identity: person, goal_id: goal[:id])
      expect(view.fetch(:goal)).to include(reason: :missing_review)
      expect(stages).not_to include('work', 'verify')
    end

    it 'discards an in-flight challenge and cannot recreate the goal by replaying the original turn' do
      input = { identity: person, conversation_id: 'c', exchange_id: 'start', content: human, event_key: 'b' * 64 }
      expect(described_class.observe_turn(**input)).to include(observed: true)
      described_class.heartbeat
      target = goal
      operator[:while_reviewing] = lambda do
        result = described_class.record_concept_feedback(identity: person, concept_id: target.fetch(:need_id),
                                                         outcome: 'forgotten', confirm: true, evidence_id: 'retract')
        expect(result).to include(recorded: true)
      end
      expect(IndividualityDemo.idle_tick[:status]).to eq(:planned)
      IndividualityDemo.idle_tick
      expect(reviews.size).to eq(1)
      expect(stages).not_to include('work', 'verify')
      stages.clear
      bind_host
      expect(described_class.goal_review(identity: person, goal_id: target[:id])).to include(reason: :not_found)
      expect(described_class.observe_turn(**input)).to include(observed: false, reason: :duplicate)
      expect(report).to include(observations: 1, concepts: [], pursuits: [])
      expect(stages).to be_empty
    end

    it 'cannot verify a quotation that does not appear in the reviewed draft' do
      operator[:quote] = 'The process ran and passed.'
      submit(text: human)
      3.times { IndividualityDemo.idle_tick }
      expect(stages).to include('work', 'verify')
      expect(goal[:verified]).to be(false)
      expect(goal).not_to have_key(:artifact)
    end

    it 'requires the verifier to quote the draft itself, even when the appended assessment is accurate' do
      operator[:quote] = '[Plexus · agreement · same model ID]'
      submit(text: human)
      3.times { IndividualityDemo.idle_tick }
      expect(stages).to include('verify')
      expect(goal).not_to have_key(:artifact)
      expect(goal[:verified]).to be(false)
    end

    it 'withholds the result after restart if the reviewer is no longer available' do
      prepared = prepare_work
      stages.clear
      research = Legion::Extensions::Agentic::Executive::GoalManagement::Research
      allow(research).to receive(:bounded_review?).and_return(false)
      bind_host
      expect(goal).to include(review_status: 'withheld', verified: false)
      expect(goal).not_to have_key(:artifact)
      view = described_class.goal_review(identity: person, goal_id: prepared[:id])
      expect(view).to include(research_status: 'withheld', research_withheld: true)
      expect(stages).to be_empty
    end

    context 'when a draft contradicts the actual assessment' do
      let(:note) { 'Plexus assessment is agreement. Check the exits before admitting the audience.' }

      it 'cannot override a disagreement with model-generated agreement' do
        operator[:assessment] = 'disagreement'
        submit(text: human)
        3.times { IndividualityDemo.idle_tick }
        expect(stages).to include('work')
        expect(goal[:verified]).to be(false)
        expect(goal).not_to have_key(:artifact)
        bind_host
        expect(goal).not_to have_key(:artifact)
        view = described_class.goal_review(identity: person, goal_id: goal[:id])
        expect(view.fetch(:goal)).to include(status: 'blocked', reason: :invalid_review)
      end
    end

    it 'cannot request a challenge after the independent check rejects the proposed need' do
      operator[:accept] = false
      submit(text: human)
      expect(report).to include(observations: 1, concepts: [], pursuits: [])
      expect(queries).to be_empty
      expect(reviews).to be_empty
    end

    context 'without an authorized reviewer' do
      let(:advertised) { [tool] }

      it 'stays blocked through restart until the owner retries with access restored' do
        submit(text: human)
        2.times { IndividualityDemo.idle_tick }
        expect(goal).to include(requires_review: true, verified: false, status: 'blocked')
        expect(reviews).to be_empty
        expect(stages).not_to include('work', 'verify')
        stages.clear
        bind_host
        view = described_class.goal_review(identity: person, goal_id: goal[:id])
        expect(view.fetch(:goal)).to include(reason: :missing_review)
        expect(stages).to be_empty

        advertised << plexus
        command = { identity: person, goal_id: goal[:id], outcome: 'retry', evidence_id: 'review-returned' }
        expect(described_class.record_goal_feedback(**command)).to include(recorded: true)
        expect(described_class.record_goal_feedback(**command)).to include(recorded: false, reason: :duplicate)
        expect(goal).to include(stage: 'plan', requires_review: true, requires_evidence: true)
        3.times { IndividualityDemo.idle_tick }
        expect(goal).to include(status: 'ready', verified: true)
        expect(queries).to eq([requirement[:references], requirement[:references]])
        expect(reviews.size).to eq(1)
        expect(report[:observations]).to eq(1)
      end
    end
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
