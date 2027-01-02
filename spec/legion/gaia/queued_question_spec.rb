# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'

RSpec.describe Legion::Gaia, 'a previously interpreted question during queued learning' do
  include_context 'a verified GAIA partnership'
  include_context 'a deferred GAIA interpretation'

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
  let(:source) { "En cada #{topic}, necesito que #{rule.sub('rechaza', 'rechace').sub('espera', 'espere')}." }
  let(:replacement) { rule.sub('máximo 7', 'máximo 3') }
  let(:change) { "Corrijo el requisito de la #{topic}: en lugar de 7, #{replacement.sub('rechaza', 'debe rechazar')}." }
  let(:refusal) { "No quiero cambiar de 7 a 3 por cada 1000 registros el límite de rechazos en la #{topic}." }
  let(:withdrawal) { "Olvida el requisito de la #{topic} sobre los rechazos del lector anterior." }
  let(:nominate) { true }
  let(:approve_change) { true }
  let(:during_review) { [] }

  before do
    install_worker_principal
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
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      input = Legion::JSON.load(messages.last.fetch(:content))
      calls << input
      data = input[:candidates] ? vote(input) : extract(input)
      narration(text: Legion::JSON.dump(data))
    end
  end

  def extract(input)
    text = input[:human]
    prior = input[:prior].find { |row| row[:kind] == 'need' && row[:topic] == topic }
    result = { domain: 'general', topic: topic, cues: [], preferences: [], signals: [], concepts: [], relevant_ids: [],
               direction: { check: '', countercheck: '', evidence: '', ref: '' } }
    if text == question && prior && nominate
      result[:relevant_ids] << prior[:ref]
    elsif text == source || ([change, withdrawal].include?(text) && prior)
      action = { source => 'assert', change => 'correct', withdrawal => 'forget' }.fetch(text)
      value = { source => rule, change => replacement, withdrawal => '' }.fetch(text)
      result[:concepts] << { kind: 'need', action: action, topic: prior ? '' : topic, scope: 'standing', value: value,
                             source: 'explicit', ref: prior ? prior[:ref] : '', evidence: text,
                             confidence: 0.96, cues: [],
                             evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '',
                                                     references: [] },
                             review_requirement: { kind: 'none', claim: '', evidence: '' },
                             deliverable_requirement: [] }
    end
    result
  end

  def vote(input)
    during_review.shift&.call if input[:human] == change
    checks = input[:candidates].map do |row|
      expected = { source => 'assert', change => 'correct', withdrawal => 'forget' }[input[:human]]
      allowed = row[:group] == 'concepts' && row[:evidence] == input[:human] && row.dig(:proposal, :action) == expected
      allowed = false if expected == 'correct' && !approve_change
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

  context 'when the named condition retains a longer scoped subject' do
    let(:topic) { 'revisión de los paquetes de Cedro' }
    let(:short_name) { 'revisión de paquetes de Cedro' }
    let(:source) { super().sub(topic, short_name) }
    let(:question) { "En la #{topic}, el lector rechazó cinco registros. ¿Se cumple el límite?" }
    let(:change) { source.sub('máximo 7', 'máximo 3') }

    [true, false].each do |wait|
      it "replaces only the cited condition across a restart with waiting #{wait}" do
        establish
        old = report[:concepts].first
        Legion::Settings.with_overlay(gaia: { learning: { wait_for_interpretation: wait } }) do
          event = observe('update', text: change)
          if wait
            expect(event).to include(learned: true, interpretation_status: :interpreted)
          else
            expect(event).to include(learned: false, interpretation_status: :queued)
            expect(report[:concepts]).to eq([old])
            expect(finish('update')).to include(success: true, status: :learned)
          end
        end
        expect(calls.last[:candidates]).to contain_exactly(include(prior: include(topic: topic, value: rule)))
        restart
        expect(report[:concepts]).to contain_exactly(include(topic: topic, value: replacement))
        observe('new')
        expect(facts('new')).to be_empty
        expect(finish('new')).to include(success: true)
        observe('again')
        expect(facts('again')).to contain_exactly(include(text: include(replacement)))
      end
    end

    it 'keeps a short reference ineligible outside the signed history window' do
      establish
      original = report[:concepts]
      options = { agentic: { language: { partner: { max_recent_messages: 0 } } } }
      Legion::Settings.with_overlay(extensions: options) do
        expect(observe('no-history', text: change)).to include(interpretation_status: :queued)
        expect(finish('no-history')).to include(success: true, status: :interpreted)
      end
      expect(report[:concepts]).to eq(original)
      expect(calls.none? { |entry| entry[:candidates] }).to be(true)
    end

    context 'when the restatement also changes a qualifier' do
      let(:change) { super().sub('lector anterior', 'lector suplente') }

      it 'requires the prior human wording outside the changed amount' do
        establish
        original = report[:concepts]
        expect(observe('qualifier', text: change)).to include(interpretation_status: :queued)
        expect(finish('qualifier')).to include(success: true, status: :interpreted)
        expect(report[:concepts]).to eq(original)
      end
    end

    context 'when the reviewer vetoes the signed restatement' do
      let(:approve_change) { false }

      it 'cannot turn an exact occurrence into independent approval' do
        establish
        original = report[:concepts]
        observe('no-consent', text: change)
        expect(finish('no-consent')).to include(success: true, status: :interpreted)
        expect(calls.last[:candidates]).to contain_exactly(include(evidence: change, prior: include(topic: topic)))
        expect(report[:concepts]).to eq(original)
      end
    end

    context 'when the person changes only the amount several times' do
      let(:edits) do
        %w[7 3 6 4].to_h do |n|
          [source.sub('máximo 7', "máximo #{n}"), rule.sub('máximo 7', "máximo #{n}")]
        end
      end

      def extract(input)
        result = super
        old = input[:prior].find { |row| row[:kind] == 'need' && row[:topic] == topic }
        value = edits[input[:human]]
        return result unless old && value

        claim = { kind: 'need', action: 'correct', scope: 'standing', topic: '', ref: old[:ref], source: 'explicit',
                  confidence: 0.96, cues: [], evidence: input[:human], value: value,
                  evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
                  review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
        result.merge(concepts: [claim])
      end

      def vote(input)
        return super unless input[:candidates].first&.dig(:prior) && edits.key?(input[:human])

        checks = input[:candidates].map do |row|
          approved = row[:evidence] == input[:human] && row.dig(:proposal, :value) == edits[input[:human]]
          { ref: row[:ref], supported: approved && approve_change }
        end
        { checks: checks }
      end

      def revise(id, limit, wait: false)
        text = source.sub('máximo 7', "máximo #{limit}")
        Legion::Settings.with_overlay(gaia: { learning: { wait_for_interpretation: wait } }) do
          update = observe(id, text: text)
          if wait
            expect(update).to include(learned: true, interpretation_status: :interpreted)
          else
            expect(update).to include(learned: false, interpretation_status: :queued)
            expect(finish(id)).to include(success: true, status: :learned)
          end
        end
        restart
        expect(report[:concepts]).to contain_exactly(include(value: edits.fetch(text)))
      end

      it 'renews only the latest signed amendment across both review modes and repeated amounts' do
        establish
        %w[3 6 4 7 3].each_with_index do |limit, index|
          id = "change-#{index}"
          revise(id, limit, wait: index.odd?)
          context = store.read(identity: person)[:contexts].first
          signed = context[:last_inputs].select { |entry| entry[:human_proof] }
          expect(signed.map { |entry| entry[:id] }).to eq(report[:concepts].first[:evidence_ids])
          expect(signed.size).to eq(1)
          expect(Legion::JSON.dump(context)).not_to include(source, change, 'amendment_digest')
        end
        expect(report[:observations]).to eq(7)
      end

      it 'does not credit the same request twice or let a spent job replace a newer limit' do
        establish
        revise('first-change', 3)
        before = report[:concepts]
        calls.clear
        expect(observe('first-change', text: change)).to include(observed: false, learned: false, reason: :duplicate)
        expect(calls).to be_empty
        expect(report[:concepts]).to eq(before)
        revise('second-change', 6)
        expect(finish('first-change')).to include(success: false, status: :stale)
        expect(report[:observations]).to eq(4)
      end

      it 'does not reopen the previous dialogue from the new marker' do
        establish
        revise('first-change', 3)
        calls.clear
        result = described_class.observe_turn(identity: person, conversation_id: 'first-change', exchange_id: 'query',
                                              content: question, event_key: Digest::SHA256.hexdigest('query'),
                                              cold_human: true) { [{ role: :user, content: change }] }
        expect(result).to include(interpretation_status: :queued)
        expect(finish('query')).to include(success: true)
        expect(calls.first[:recent_turns]).to be_nil
      end

      it 'keeps the revised target private and requires a current history window' do
        establish
        revise('first-change', 3, wait: true)
        original = report[:concepts]
        text = source.sub('máximo 7', 'máximo 6')
        observe('peer', text: text, owner: 'peer')
        expect(finish('peer')).to include(success: true, status: :interpreted)
        expect(Array(report(user: 'peer')[:concepts])).to be_empty
        observe('other', text: text, project: 'south')
        expect(finish('other')).to include(success: true, status: :interpreted)
        expect(Array(report(project: 'south')[:concepts])).to be_empty
        %i[max_recent_bytes max_recent_messages].each do |key|
          limits = { agentic: { language: { partner: { key => 0 } } } }
          Legion::Settings.with_overlay(extensions: limits) do
            observe(key.to_s, text: text)
            expect(finish(key.to_s)).to include(success: true, status: :interpreted)
          end
        end
        expect(report[:concepts]).to eq(original)
      end

      it 'cannot restore a forgotten need from an older amendment' do
        establish
        revise('first-change', 3)
        result = described_class.record_concept_feedback(identity: person, concept_id: report[:concepts].first[:id],
                                                         evidence_id: 'forget', outcome: 'forgotten', confirm: true)
        expect(result).to include(recorded: true)
        restart
        observe('again', text: source.sub('máximo 7', 'máximo 6'))
        expect(finish('again')).to include(success: true, status: :interpreted)
        expect(report[:concepts]).to be_empty
      end

      it 'cannot finish a queued amendment after erasure' do
        establish
        revise('first-change', 3)
        observe('next', text: source.sub('máximo 7', 'máximo 6'))
        expect(described_class.erase_private_mind!(identity: person)).to include(erased: true)
        expect(finish('next')).to include(success: false, status: :stale)
        restart
        expect(store.read(identity: person)).to be_nil
      end
    end

    context 'when the reviewer vetoes the exact correction' do
      let(:approve_change) { false }
      let(:change) { "Corrijo el requisito de la #{topic}. Ahora #{replacement.sub('rechaza', 'debe rechazar')}." }

      it 'retains the former rule only after the referenced comparison goes to review' do
        establish
        original = report[:concepts]
        expect(observe('amend', text: change)).to include(learned: false, interpretation_status: :interpreted)
        expect(calls.last[:candidates]).to contain_exactly(include(evidence: change, prior: include(topic: topic)))
        restart
        expect(report[:concepts]).to eq(original)
      end
    end

    context 'when the interpreter names a different project in its proposed edit' do
      let(:change) { "Corrijo el requisito de la #{topic.sub('Cedro', 'Olivo')}. Ahora #{replacement}." }

      it 'keeps an unrelated change out even if the reviewer would approve the wrong nomination' do
        establish
        original = report[:concepts]
        expect(observe('crossed', text: change)).to include(learned: false, interpretation_status: :interpreted)
        expect(calls.none? { |entry| entry[:candidates] }).to be(true)
        restart
        expect(report[:concepts]).to eq(original)
        observe('same')
        expect(facts('same')).to contain_exactly(include(text: include(rule)))
      end
    end
  end

  context 'when a new statement gives only a revised amount' do
    let(:change) { "En cada #{topic}, necesito que #{replacement.sub('rechaza', 'rechace').sub('espera', 'espere')}." }

    [%w[7 3], %w[3 7]].each do |prior, revised|
      context "when the maximum moves from #{prior} to #{revised}" do
        let(:rule) { super().sub('máximo 7', "máximo #{prior}") }
        let(:replacement) { rule.sub("máximo #{prior}", "máximo #{revised}") }

        [true, false].each do |wait|
          it "retires the earlier link and requires a fresh nomination with waiting #{wait}" do
            establish
            observe('delivered')
            offer = advice(thread: 'delivered', id: 'delivered')
            expect(deliver(offer, 'delivered')).to include(recorded: true)
            expect(finish('delivered')).to include(success: true)
            link = { identity: person, response_id: 'reply-delivered' }
            expect(described_class.response_conversation(**link)).to eq('delivered')
            calls.clear

            Legion::Settings.with_overlay(gaia: { learning: { wait_for_interpretation: wait } }) do
              update = observe('revise', text: change)
              if wait
                expect(update).to include(interpretation_status: :interpreted, learned: true)
                expect(jobs).not_to have_key('revise')
              else
                expect(update).to include(interpretation_status: :queued, learned: false)
                expect(calls).to be_empty
                expect(report[:concepts]).to contain_exactly(include(value: rule))
                expect(finish('revise')).to include(success: true, status: :learned)
                expect(finish('revise')).to include(success: false, status: :stale)
              end
            end

            expect(calls.size).to eq(2)
            expect(calls.last[:candidates]).to contain_exactly(
              include(prior: include(value: rule), proposal: include(action: 'correct', value: replacement))
            )
            expect(described_class.response_conversation(**link)).to be_nil
            expect(report[:observations]).to eq(4)
            event = Digest::SHA256.hexdigest(Legion::JSON.dump(%w[input revise revise]))
            expect(report[:concepts]).to contain_exactly(include(value: replacement, evidence_ids: [event]))
            restart
            expect(observe('recheck')).to include(interpretation_status: :queued)
            expect(facts('recheck')).to be_empty
            expect(finish('recheck')).to include(success: true)
            observe('repeat')
            expect(facts('repeat')).to contain_exactly(include(text: include(replacement)))
          end
        end
      end
    end

    [
      ['el lector anterior espera como máximo 10 ms antes de volver a consultar la cola', '10 ms', '8 ms'],
      ['el lector anterior rechaza como máximo 12% de los registros de la cola', '12%', '9%']
    ].each do |condition, previous, updated|
      context "when #{previous} changes to #{updated}" do
        let(:rule) { condition }
        let(:replacement) { rule.sub(previous, updated) }

        it 'retains the new limit through an independent queued review and restart' do
          establish
          expect(observe('revise', text: change)).to include(interpretation_status: :queued, learned: false)
          expect(finish('revise')).to include(success: true, status: :learned)
          expect(calls.last[:candidates]).to contain_exactly(include(prior: include(value: rule),
                                                                     proposal: include(value: replacement)))
          restart
          expect(report[:concepts]).to contain_exactly(include(value: replacement))
        end
      end
    end

    context 'when the proposed revision also changes units' do
      let(:rule) { 'el lector anterior rechaza como máximo 7% de los registros de la cola' }
      let(:replacement) { rule.sub('7%', '3‰') }

      it 'does not reinterpret a different unit as an amount-only edit' do
        establish
        expect(observe('change-units', text: change)).to include(interpretation_status: :queued)
        expect(finish('change-units')).to include(success: false, status: :stale)
        restart
        expect(report[:concepts]).to contain_exactly(include(value: rule))
      end
    end

    context 'when a Japanese limit has no spaces around the number' do
      let(:topic) { '印刷前の待ち時間' }
      let(:rule) { '印刷前の待ち時間は最大10秒とする' }
      let(:replacement) { rule.sub('10秒', '8秒') }
      let(:source) { "毎回の試し刷りでは#{rule}必要がある。" }
      let(:change) { "次回から毎回の試し刷りでは#{replacement}必要がある。" }
      let(:question) { '試し刷りのときの印刷前の待ち時間はどのくらいですか？' }

      it 'updates just the amount and keeps the readback in the same language' do
        establish
        expect(observe('shorter', text: change)).to include(interpretation_status: :queued)
        expect(finish('shorter')).to include(success: true, status: :learned)
        restart
        expect(report[:concepts]).to contain_exactly(include(value: replacement))
      end
    end

    it 'rejects a stale result after the owner replaces the same rule during review' do
      establish
      expect(observe('pending', text: change)).to include(interpretation_status: :queued)
      current_rule = rule.sub('máximo 7', 'máximo 5')
      during_review << lambda do
        applied = described_class.record_concept_feedback(
          identity: person, concept_id: report[:concepts].first[:id], evidence_id: 'owner',
          outcome: 'corrected', replacement: current_rule
        )
        expect(applied).to include(recorded: true)
      end
      expect(finish('pending')).to include(success: false, status: :stale)
      expect(during_review).to be_empty
      restart
      expect(report[:concepts]).to contain_exactly(include(value: current_rule))
    end

    it 'refuses a queued edit after a later contact in the same scope' do
      establish
      observe('pending', text: change)
      observe('latest', text: '¿A qué hora llega el tren?')
      expect(finish('pending')).to include(success: false, status: :stale)
      expect(report[:concepts]).to contain_exactly(include(value: rule))
    end

    context 'with a negative independent verdict' do
      let(:approve_change) { false }

      it 'keeps the original entry without teaching the replacement' do
        establish
        original = report[:concepts]
        expect(observe('vetoed', text: change)).to include(interpretation_status: :queued)
        expect(finish('vetoed')).to include(success: true, status: :interpreted)
        expect(calls.last[:candidates]).to contain_exactly(include(proposal: include(action: 'correct')))
        expect(report[:concepts]).to eq(original)
      end
    end

    context 'with an inverted reading of the quantities' do
      let(:replacement) { rule.sub('7 de cada 1000', '1000 de cada 7') }
      let(:change) { source.sub('máximo 7', 'máximo 3') }

      it 'keeps a mismatched numerator and denominator out of the standing rule' do
        establish
        original = report[:concepts]
        expect(observe('incorrect', text: change)).to include(interpretation_status: :queued)
        expect(finish('incorrect')).to include(success: true, status: :interpreted)
        expect(calls.size).to eq(1)
        expect(report[:concepts]).to eq(original)
      end
    end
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
