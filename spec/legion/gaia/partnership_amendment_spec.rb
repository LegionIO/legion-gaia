# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'delivery links after a reviewed amendment' do
  include_context 'a verified GAIA partnership'

  let(:project) { 'studio' }
  let(:need) { 'For every firing I need a short draft for inspecting ceramic samples.' }
  let(:repeat) { 'For the ceramic samples, I need a draft.' }
  let(:changed) { "#{repeat} Include kiln temperature." }
  let(:show) { 'Show me the saved Glaze worksheet.' }
  let(:helpful) { 'The ceramic samples worksheet helped me identify the glaze.' }
  let(:unhelpful) { 'The ceramic samples worksheet missed the glaze I needed.' }
  let(:withdrawal) { 'Forget my ceramic samples worksheet.' }
  let(:mixed) { "#{repeat} #{withdrawal}" }
  let(:review) { {} }

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |messages:, **|
      expect(db.in_transaction?).to be(false)
      input = Legion::JSON.load(messages.last.fetch(:content))
      { valid: true, data: reply(input: input) }
    end
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      expect(db.in_transaction?).to be(false)
      input = Legion::JSON.load(messages.last.fetch(:content))
      narration(text: Legion::JSON.dump(reply(input: input)))
    end
  end

  def reply(input:, **)
    case input[:stage]
    when 'plan'
      { objective: 'Create a record of glaze batches.', benefit: 'Match kiln notes with each physical sample.',
        steps: ['Identify each sample.', 'Describe its finish.'],
        criteria: ['One code per sample.', 'Record the surface color.'] }
    when 'work'
      { title: 'Glaze worksheet',
        body: 'Use a unique code for each sample. Record the surface color before and after firing.' }
    when 'verify'
      { passed: true, quotes: ['unique code for each sample', 'Record the surface color'],
        reason: 'A separate code and color entry identify each sample.' }
    else
      return interpret(input: input) unless input[:candidates]

      review[:pause]&.call(input[:human])
      { checks: input[:candidates].map { |item| { ref: item[:ref], supported: input[:human] != review[:deny] } } }
    end
  end

  def interpret(input:, **)
    text = input.fetch(:human)
    return mixed_amendment(input:) if text == mixed

    turn = { domain: 'general', topic: 'ceramic samples', cues: [], relevant_ids: [], preferences: [], signals: [],
             concepts: [], direction: { check: '', countercheck: '', evidence: '', ref: '' } }
    kind = [show, helpful, unhelpful].include?(text) ? 'goal' : 'need'
    ref = input[:prior].find { |row| row[:kind] == kind }&.fetch(:ref)
    return turn unless ref || text == need

    if text == show
      return turn.except(:direction).merge(relevant_ids: [ref],
                                           work_request: { ref: ref,
                                                           evidence: text })
    end

    action = { need => 'assert', repeat => 'correct', changed => 'correct', helpful => 'helpful',
               unhelpful => 'unhelpful', withdrawal => 'forget' }.fetch(text)
    claim = { kind: kind, scope: input[:project_context] ? 'project' : 'standing', action: action, ref: ref || '',
              value: '', topic: '', cues: [], source: 'explicit', confidence: 0.97, evidence: text,
              evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
              review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
    claim.merge!(topic: turn[:topic], value: 'Worksheet for inspecting ceramic samples') if text == need
    if [need, repeat, changed].include?(text)
      criteria = text == changed ? ['Include kiln temperature'] : []
      claim[:deliverable_requirement] = [{ format: 'draft', evidence: text, criteria: criteria }]
    end
    turn.merge(concepts: [claim], relevant_ids: Array(ref))
  end

  def mixed_amendment(input:, **)
    change = interpret(input: input.merge(human: repeat))
    goal = input[:prior].find { |item| item[:kind] == 'goal' }
    hold = interpret(input: input.merge(human: withdrawal))[:concepts].first
    change[:concepts] << hold.merge(kind: 'goal', ref: goal.fetch(:ref))
    change
  end

  def send_turn(text:, id:, scope: project, thread: 'studio', **)
    described_class.observe_turn(identity: person, conversation_id: thread, exchange_id: id,
                                 content: text, project: scope, **)
  end

  def deliver
    submit(text: need, project: project, thread: 'studio', id: 'first')
    %i[planned drafted ready].each { |step| expect(IndividualityDemo.idle_tick[:initiative]).to include(status: step) }
    goal = report(project: project).fetch(:pursuits).fetch(0)
    expect(goal).to include(status: 'ready', verified: true)
    submit(text: show, project: project, id: 'show', thread: 'display')
    offer = advice(id: 'show', thread: 'display')
    item = offer.fetch(:partner_context_items).find { |entry| entry[:kind] == 'artifact' }
    applied = { delivery_status: :returned, conversation_id: 'display', exchange_id: 'show', response_id: 'receipt',
                adjustment_ids: [item.fetch(:id)], context_key: offer[:selected].fetch(:context_key) }
    receipt = described_class.record_response_applied(advisory_id: offer[:advisory_id], identity: person, applied:) do
      item.fetch(:text)
    end
    expect(receipt).to include(recorded: true, durable: true)
    goal
  end

  def rate(text: helpful, id: 'grade', **)
    send_turn(text: text, thread: 'display', id: id, in_reply_to: 'receipt')
  end

  def dialogue
    described_class.dialogue_scope(identity: person)
  end

  def during_rating
    release = pending = nil
    entered = Queue.new
    release = Queue.new
    review[:pause] = lambda do |text|
      next unless text == helpful

      entered << true
      raise 'Timed out waiting for the amendment' unless release.pop(timeout: 10)
    end
    pending = Thread.new { rate }
    expect(entered.pop(timeout: 5)).to be(true)
    yield
    release << true
    expect(pending.join(5)).to equal(pending)
    pending.value
  ensure
    release << true if release
    pending&.join(5)
  end

  it 'keeps a verified delivery rateable once across a repeated condition and restart' do
    goal = deliver
    previous = dialogue
    repeated = send_turn(text: repeat, id: 'repeat')
    expect(repeated).to include(observed: true, interpretation_status: :interpreted, evidence_changes: [])
    expect(Array(advice(id: 'repeat', thread: 'studio')[:partner_context_items]))
      .not_to include(include(kind: 'artifact'))
    expect(report(project: project)[:pursuits]).to contain_exactly(include(id: goal[:id], verified: true))
    restart
    expect(dialogue).to eq(previous)
    expect(rate[:evidence_changes]).to include(:feedback)
    expect(report(project: project)[:pursuits]).to contain_exactly(include(id: goal[:id], outcome: 'helpful'))
    expect(rate(text: unhelpful, id: 'second')[:evidence_changes]).not_to include(:feedback)
  end

  it 'does not disturb another project or turn an unrelated amendment into a rating' do
    goal = deliver
    submit(text: need, project: 'other', thread: 'other', id: 'second')
    old = dialogue
    expect(send_turn(text: repeat, id: 'repeat', scope: 'other', thread: 'other')[:evidence_changes]).to be_empty
    expect(dialogue).to eq(old)
    foreign = send_turn(text: helpful, id: 'foreign', scope: 'other', thread: 'display', in_reply_to: 'receipt')
    expect(foreign[:evidence_changes]).not_to include(:feedback)
    expect(rate(text: unhelpful)[:evidence_changes]).to include(:feedback)
    expect(report(project: project)[:pursuits]).to contain_exactly(include(id: goal[:id], outcome: 'unhelpful'))
    expect(report(project: 'other')[:pursuits].first[:outcome]).to be_nil
  end

  it 'retains a pending vote when the reviewer refused the amendment' do
    deliver
    old = dialogue
    review[:deny] = changed
    expect(send_turn(text: changed, id: 'rejected')[:evidence_changes]).to be_empty
    expect(dialogue).to eq(old)
    expect(rate[:evidence_changes]).to include(:feedback)
  end

  it 'retires the old link after a genuinely changed requirement' do
    goal = deliver
    old = dialogue
    expect(send_turn(text: changed, id: 'changed')[:evidence_changes]).to include(:concepts)
    expect(dialogue).not_to eq(old)
    restart
    expect(rate[:evidence_changes]).not_to include(:feedback)
    expect(report(project: project)[:pursuits].map { |row| row[:id] }).not_to include(goal[:id])
  end

  it 'keeps a concurrent judgment when the other conversation merely repeated the requirement' do
    goal = deliver
    response = during_rating { send_turn(text: repeat, id: 'repeat') }
    expect(response[:evidence_changes]).to include(:feedback)
    expect(report(project: project)[:pursuits]).to contain_exactly(include(id: goal[:id], outcome: 'helpful'))
  end

  it 'does not restore a withdrawn need when a prior review finishes late' do
    goal = deliver
    response = during_rating do
      outcome = described_class.record_concept_feedback(identity: person, project: project,
                                                        concept_id: goal.fetch(:need_id), outcome: 'forgotten',
                                                        evidence_id: 'remove', confirm: true)
      expect(outcome).to include(recorded: true)
    end
    expect(Array(response[:evidence_changes])).not_to include(:feedback)
    restart
    expect(report(project: project).values_at(:concepts, :hypotheses, :pursuits)).to eq([[], [], []])
    expect(send_turn(text: repeat, id: 'after')[:evidence_changes]).to be_empty
    expect(report(project: project)[:pursuits]).to be_empty
  end

  it 'discards a judgment that overlaps a real change of criteria' do
    original = deliver
    response = during_rating { send_turn(text: changed, id: 'new-criteria') }
    expect(Array(response[:evidence_changes])).not_to include(:feedback)
    restart
    replacement = report(project: project)[:pursuits].fetch(0)
    expect(replacement[:id]).not_to eq(original[:id])
    expect(replacement[:outcome]).to be_nil
    expect(replacement[:verified]).to be(false)
  end

  it 'does not make an old delivery rateable again by lifting a withdrawal hold' do
    goal = deliver
    previous = dialogue
    send_turn(text: withdrawal, id: 'hold')
    expect(dialogue).not_to eq(previous)
    expect(report(project: project)[:pursuits].first).to include(paused: true)
    result = described_class.record_concept_feedback(identity: person, project: project, outcome: 'kept',
                                                     concept_id: goal.fetch(:need_id), evidence_id: 'keep')
    expect(result).to include(recorded: true)
    restart
    expect(rate[:evidence_changes]).not_to include(:feedback)
    expect(report(project: project)[:pursuits].first[:outcome]).to be_nil
  end

  it 'honors a withdrawal in the same turn as a redundant amendment' do
    goal = deliver
    previous = dialogue
    send_turn(text: mixed, id: 'mixed')
    expect(dialogue).not_to eq(previous)
    restart
    expect(report(project: project)[:pursuits]).to contain_exactly(include(id: goal[:id], paused: true))
    expect(rate[:evidence_changes]).not_to include(:feedback)
    expect(report(project: project)[:pursuits].first[:outcome]).to be_nil
  end
end
