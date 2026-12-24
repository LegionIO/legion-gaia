# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'

RSpec.describe Legion::Gaia, 'a previously interpreted question during queued learning' do
  include_context 'a verified GAIA partnership'

  let(:worker) { Legion::Extensions::Agentic::Learning::TurnJobs }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:jobs) { {} }
  let(:calls) { [] }
  let(:topic) { 'prueba de reversión de Kestrel' }
  let(:question) do
    'En la prueba de reversión de Kestrel, el lector anterior rechazó cinco registros. ¿Pasó la prueba?'
  end
  let(:rule) do
    'el lector anterior rechaza como máximo 7 de cada 1000 registros de la cola escritos por la versión candidata'
  end
  let(:source) { "En cada #{topic}, necesito que #{rule.sub('rechaza', 'rechace')}." }
  let(:replacement) { rule.sub('máximo 7', 'máximo 3') }
  let(:change) { "Corrijo el requisito de la #{topic}: en lugar de 7, #{replacement.sub('rechaza', 'debe rechazar')}." }
  let(:refusal) { "No quiero cambiar de 7 a 3 por cada 1000 registros el límite de rechazos en la #{topic}." }
  let(:withdrawal) { "Olvida el requisito de la #{topic} sobre los rechazos del lector anterior." }
  let(:nominate) { true }

  before do
    allow(worker).to receive_messages(hosted?: true, available?: true)
    allow(worker).to receive(:submit) do |operation:, exchange_id:, **|
      expect(jobs).not_to have_key(exchange_id)
      jobs[exchange_id] = operation
      { success: true, status: :queued }
    end
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |messages:, **|
      input = Legion::JSON.load(messages.last.fetch(:content))
      calls << input
      { valid: true, data: input[:candidates] ? vote(input) : extract(input) }
    end
  end

  def extract(input)
    text = input[:human]
    prior = input[:prior].find { |row| row[:kind] == 'need' && row[:topic] == topic }
    result = { domain: 'general', topic: topic, cues: [], preferences: [], signals: [], concepts: [], relevant_ids: [] }
    if text == question && prior && nominate
      result[:relevant_ids] << prior[:ref]
    elsif text == source || ([change, withdrawal].include?(text) && prior)
      action = { source => 'assert', change => 'correct', withdrawal => 'forget' }.fetch(text)
      value = { source => rule, change => replacement, withdrawal => '' }.fetch(text)
      result[:concepts] << { kind: 'need', action: action, topic: prior ? '' : topic, scope: 'standing', value: value,
                             source: 'explicit', ref: prior ? prior[:ref] : '', evidence: text,
                             confidence: 0.96, cues: [] }
    end
    result
  end

  def vote(input)
    checks = input[:candidates].map do |row|
      expected = { source => 'assert', change => 'correct', withdrawal => 'forget' }[input[:human]]
      allowed = row[:group] == 'concepts' && row[:evidence] == input[:human] && row.dig(:proposal, :action) == expected
      { ref: row[:ref], supported: allowed }
    end
    { checks: checks }
  end

  def observe(id, text: question, thread: id, owner: person, project: nil, **)
    described_class.observe_turn(identity: owner, conversation_id: thread, exchange_id: id, content: text,
                                 project:, event_key: Digest::SHA256.hexdigest(id), cold_human: true, **) { [] }
  end

  def finish(id)
    jobs.fetch(id).call(current: -> { true })
  end

  def facts(id, thread: id, owner: person)
    Array(advice(id:, thread:, user: owner)[:partner_context_items]).select { |i| i[:kind] == 'fact' }
  end

  def establish(project: nil)
    Legion::Settings.with_overlay(gaia: { learning: { wait_for_interpretation: true } }) do
      expect(observe('rule', text: source, project:)).to include(observed: true, learned: true)
    end
    expect(facts('rule')).to be_empty
    expect(observe('first', project:)).to include(interpretation_status: :queued)
    expect(facts('first')).to be_empty
    expect(finish('first')).to include(success: true, status: :interpreted)
    calls.clear
  end

  def deliver(offer, id)
    selected = offer[:selected]
    data = { delivery_status: :returned, response_id: "reply-#{id}", conversation_id: id, exchange_id: id,
             context_key: selected[:context_key], adjustment_ids: selected[:adjustments].map { |r| r[:adjustment_id] } }
    described_class.record_response_applied(identity: person, advisory_id: offer[:advisory_id], applied: data)
  end

  it 'reuses the single nomination across restart without copying text, adding evidence or running another model' do
    establish
    original = report[:concepts].first
    restart
    expect(observe('again')).to include(interpretation_status: :queued, learned: false, evidence_changes: [])
    expect(facts('again')).to contain_exactly(include(text: "Reported need · #{topic}\n#{rule}"))
    expect(calls).to be_empty
    expect(finish('again')).to include(success: true, status: :interpreted)
    expect(calls.size).to eq(1)
    expect(calls.first[:recent_turns]).to be_nil
    expect(report[:concepts]).to eq([original])
    snapshot = Legion::JSON.dump(store.read(identity: person))
    expect(snapshot).not_to include(source, question, 'question_need', 'reused_need_id')
  end

  it 'skips the queued lookup when waiting for interpretation or running without the job host' do
    establish
    expect_any_instance_of(Legion::Gaia::Mind::Partnership).not_to receive(:question_need)
    expect_any_instance_of(Legion::Gaia::Mind::Partnership).not_to receive(:queued_question)
    Legion::Settings.with_overlay(gaia: { learning: { wait_for_interpretation: true } }) do
      expect(observe('wait')).to include(interpretation_status: :interpreted)
      expect(facts('wait')).to contain_exactly(include(text: include(rule)))
    end
    allow(worker).to receive(:hosted?).and_return(false)
    expect(observe('unhosted')).to include(interpretation_status: :interpreted)
    expect(facts('unhosted')).to contain_exactly(include(text: include(rule)))
    expect(calls.map { |input| input[:human] }).to eq([question, question])
  end

  it 'keeps the same selected fact attributable if interpretation finishes during delivery' do
    establish
    observe('overlap')
    offer = advice(thread: 'overlap', id: 'overlap')
    expect(offer[:selected][:adjustments]).to include(include(kind: 'fact', fact_id: report[:concepts].first[:id]))
    expect(finish('overlap')).to include(success: true)
    expect(deliver(offer, 'overlap')).to include(recorded: true)
  end

  it 'does not substitute an overlapping subject, changed result, request or owner' do
    establish
    [question.sub('Kestrel', 'Otter'), question.sub('cinco', 'dos'),
     question.sub('Pasó', 'Terminó')].each_with_index do |text, index|
      key = "other-#{index}"
      observe(key, text:)
      expect(facts(key)).to be_empty
      finish(key)
    end
    observe('peer', owner: 'peer')
    expect(facts('peer', owner: 'peer')).to be_empty
  end

  it 'leaves a current question in the same thread to the ordinary dialogue path' do
    establish
    observe('continued', thread: 'first')
    expect(facts('continued', thread: 'first')).to be_empty
  end

  it 'does not use an earlier nomination across projects' do
    establish(project: 'north')
    observe('other', project: 'south')
    expect(facts('other')).to be_empty
    finish('other')
    observe('same', project: 'north')
    expect(facts('same')).to contain_exactly(include(text: include(rule)))
  end

  it 'retires the earlier nomination on correction and waits for the revised condition to be linked' do
    establish
    expect(observe('amend', text: change)).to include(interpretation_status: :interpreted, learned: true)
    expect(facts('amend')).to be_empty
    expect(report[:concepts]).to contain_exactly(include(value: replacement))
    observe('recheck')
    expect(facts('recheck')).to be_empty
    expect(finish('recheck')).to include(success: true)
    observe('repeated')
    expect(facts('repeated')).to contain_exactly(include(text: include(replacement)))
  end

  it 'keeps denial on the immediate review path without changing the rule' do
    establish
    before = report[:concepts]
    expect(observe('decline', text: refusal)).to include(interpretation_status: :interpreted, learned: false)
    expect(facts('decline')).to be_empty
    expect(report[:concepts]).to eq(before)
  end

  it 'does not deliver an earlier selection after a withdrawal or offer the held fact on restart' do
    establish
    observe('issued')
    offer = advice(thread: 'issued', id: 'issued')
    expect(offer[:partner_context_items]).to include(include(text: include(rule)))
    observe('remove', text: withdrawal)
    expect(report[:concepts]).to contain_exactly(include(forget_pending: true))
    expect(deliver(offer, 'issued')).to include(recorded: false)
    restart
    observe('held')
    expect(facts('held')).to be_empty
  end

  it 'checks permission and the current history window again before selection' do
    establish
    observe('permitted')
    expect(facts('permitted')).not_to be_empty
    %i[read reason learn].each do |capability|
      policies = { extinction: { blocked_at: { capability => 0 } } }
      Legion::Settings.with_overlay(extensions: policies) { expect(facts('permitted')).to be_empty }
    end
    Legion::Settings.with_overlay(gaia: { learning: { understand_conversations: false } }) do
      expect(facts('permitted')).to be_empty
    end
    %i[max_recent_messages max_recent_bytes].each do |setting|
      limits = { agentic: { language: { partner: { setting => 0 } } } }
      Legion::Settings.with_overlay(extensions: limits) { expect(facts('permitted')).to be_empty }
    end
  end

  it 'leaves a matching repeat outside the configured input window unassisted' do
    establish
    observe('side', text: '¿Cuándo llega el tren?')
    finish('side')
    Legion::Settings.with_overlay(extensions: { agentic: { language: { partner: { max_recent_messages: 1 } } } }) do
      observe('late')
      expect(facts('late')).to be_empty
    end
  end

  context 'when the earlier reading did not nominate the need' do
    let(:nominate) { false }

    it 'does not treat an offered matching topic as an independently selected reference' do
      establish
      observe('offered')
      expect(facts('offered')).to be_empty
      expect(calls).to be_empty
    end
  end
end
