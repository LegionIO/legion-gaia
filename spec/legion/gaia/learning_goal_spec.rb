# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/language/narrator'
require 'legion/extensions/agentic/language/runners/dream'
require 'legion/extensions/agentic/self/reflection'
require 'legion/llm/inference/enrichment_injector'

RSpec.describe Legion::Gaia, 'learning from an unresolved observation' do
  include_context 'a verified GAIA partnership'

  let(:turns) do
    path = File.expand_path('../../../examples/conversations/rehearsal.json', __dir__)
    Legion::JSON.load(File.read(path)).fetch(:turns)
  end
  let(:proposal) do
    { objective: 'Aclarar la preparación de las cañas del oboe.',
      question: '¿Cómo preparas las cañas del oboe para el ensayo?',
      countercheck: 'Si la preparación cambia según la sala, una lista fija no serviría.' }
  end
  let(:narrative) { 'No sé si serviría una lista para cada ensayo de la orquesta.' }
  let(:related) { '¿Qué falta para revisar las cañas del oboe antes del ensayo de la orquesta?' }
  let(:substantive_reply) { 'En la orquesta preparo las cañas del oboe con el atril antes de salir al ensayo.' }
  let(:requests) { [] }
  let(:dreams) { [] }
  let(:plain_replies) { [] }
  let(:during_review) { [] }

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |messages:, **|
      input = Legion::JSON.load(messages.first.fetch(:content))
      requests << input
      { valid: true, data: interpret(input: input) }
    end
    human_reply = lambda do |messages:, **|
      expect(db.in_transaction?).to be(false)
      input = Legion::JSON.load(messages.first.fetch(:content))
      requests << input
      narration(text: Legion::JSON.dump(interpret(input: input)))
    end
    stub_gaia_chat(human_reply: human_reply) do |message:, **options|
      expect(db.in_transaction?).to be(false)
      dreams << [Legion::JSON.load(message), options]
      during_review.shift&.call
      narration(text: plain_replies.shift || Legion::JSON.dump(proposal.merge(narrative: narrative)))
    end
  end

  def interpret(input:, **)
    return { checks: input[:candidates].map { |row| { ref: row[:ref], supported: true } } } if input[:candidates]

    text = input[:human]
    known = turns.values.find { |row| row[:human] == text }
    return known[:interpretation] if known

    base = { domain: 'general', topic: '', cues: [], relevant_ids: [], preferences: [], signals: [], concepts: [] }
    if text == related
      refs = input.fetch(:prior).select { |row| row[:topic] == 'cañas del oboe' }.map { |row| row.fetch(:ref) }
      return base.merge(topic: 'cañas del oboe', cues: ['orquesta', 'cañas del oboe'], relevant_ids: refs,
                        direction: { check: '', countercheck: '', evidence: '', ref: '' })
    end
    return base unless input[:clarification]

    answer = text == 'No.' ? 'declined' : 'confirmed'
    base.merge(clarification: { ref: input[:clarification][:ref], answer: answer, confidence: 0.99, evidence: text })
  end

  def dream(**)
    described_class.registry.tick_host_for(identity: person).set_mode(mode: :dormant_active)
    described_class.heartbeat
  end

  def learn(**scope)
    submit(text: turns[:pattern][:human], id: 'first', thread: 'concert', **scope)
    expect(report(**scope)[:hypotheses].size).to eq(1)
    expect(report(**scope).dig(:activity, :learning_goal)).to be_nil
    dream
  end

  def offer(**)
    result = described_class.observe_turn(identity: person, content: related, conversation_id: 'concert',
                                          exchange_id: 'next')
    expect(result).to include(observed: true)
    advice(id: 'next', thread: 'concert')
  end

  def deliver(advisory:, **)
    visible = advisory.fetch(:partner_context_items).find { |row| row[:kind] == 'clarification' }.fetch(:id)
    applied = { adjustment_ids: [visible], visible_adjustment_ids: [visible], conversation_id: 'concert',
                exchange_id: 'next', context_key: 'global', response_id: 'answer', delivery_status: :sent }
    described_class.record_response_applied(advisory_id: advisory.fetch(:advisory_id), identity: person,
                                            applied: applied)
  end

  def answer_inquiry(rotate: true, **)
    learn
    expect(deliver(advisory: offer)).to include(durable: true)
    restart
    if rotate
      plain_replies << 'Otra posibilidad es guardar un repuesto en la sala.'
      dream
      restart
    end
    expect(report.dig(:activity, :learning_goal)).to include(status: :asked, question: proposal[:question])
    submit(text: substantive_reply, id: 'detail', thread: 'concert', in_reply_to: 'answer')
    restart
  end

  def other_observation(confidence:, **)
    text = 'Nos volvió a faltar una partitura de la orquesta para el ensayo de hoy.'
    topic = 'partituras'
    item = { kind: 'opportunity', action: 'assert', source: 'inferred', scope: 'standing',
             ref: '', topic: topic, value: 'Revisar las partituras del ensayo.', confidence: confidence,
             evidence: text, cues: [topic],
             evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
             review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
    input = { domain: 'general', cues: [topic], topic: topic, signals: [], preferences: [], relevant_ids: [],
              concepts: [item], direction: { check: '', countercheck: '', evidence: '', ref: '' } }
    turns[:another] = { human: text, interpretation: input }
    submit(text: text, thread: 'scores', id: 'scores')
  end

  context 'with a tentative stated preference' do
    let(:statement) { 'Me sirven las listas para preparar las cañas del oboe cuando hay muchos músicos.' }
    let(:confidence) { 0.70 }

    before do
      item = { kind: 'preference', action: 'assert', source: 'explicit', scope: 'standing', ref: '',
               topic: 'cañas del oboe', value: 'Una lista para preparar las cañas del oboe.',
               cues: ['orquesta', 'cañas del oboe'], confidence: confidence, evidence: statement,
               evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
               review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
      input = { domain: 'general', cues: item[:cues], topic: item[:topic], signals: [], preferences: [],
                relevant_ids: [], concepts: [item], direction: { check: '', countercheck: '', evidence: '', ref: '' } }
      turns[:pattern] = { human: statement, interpretation: input }
    end

    it 'clarifies scope below the inference support threshold without treating a reply as an instruction' do
      policy = { agentic: { memory: { partner_knowledge: { support_threshold: 0.9 } } } }
      Legion::Settings.with_overlay(extensions: policy) do
        learn
        row = report[:hypotheses].first
        expect(row).to include(kind: 'preference', source: 'explicit', scope: 'standing',
                               reason: 'needs_confirmation', confidence: 0.7)
        expect(report.dig(:activity, :learning_goal)).to include(evidence_count: 1, concept_id: row[:id])
        restart
        advisory = offer
        expect(advisory[:partner_context_items]).to contain_exactly(hash_including(text: proposal[:question]))
        expect(advisory[:partner_directives]).to be_nil
        expect(deliver(advisory: advisory)).to include(durable: true)
        restart
        text = 'Me interesa preparar las cañas del oboe según el tamaño de la orquesta.'
        submit(text: text, id: 'answer-scope', thread: 'concert', in_reply_to: 'answer')
        linked = requests.find { |request| request[:clarification] }
        expect(linked[:clarification]).to include(question: proposal[:question])
        expect(report.dig(:activity, :learning_goal, :status)).to eq(:awaiting_evidence)
        expect(report).to include(preferences: {}, concepts: [], hypotheses: [row], pursuits: [])
        confirmed = described_class.record_concept_feedback(identity: person, concept_id: row[:id],
                                                            outcome: 'confirmed', evidence_id: 'owner-confirmation')
        expect(confirmed).to include(recorded: true)
        restart
        expect(report[:concepts].first[:id]).to eq(row[:id])
        expect(report.dig(:activity, :learning_goal)).to be_nil
      end
    end

    it 'reconsiders unchanged human evidence after restart when clarification becomes eligible' do
      plain_replies << 'Todavía falta saber cuándo necesita una lista.'
      policy = { agentic: { social: { initiative: { min_confidence: 0.75 } } } }
      Legion::Settings.with_overlay(extensions: policy) do
        learn
        expect(report.dig(:activity, :learning_goal)).to be_nil
      end
      restart
      preview = described_class.mind.dream_context(identity: person, context_key: 'global')
      expect(preview[:inquiry]).to be_a(String)
      expect(preview).not_to have_key(:unchanged)
      dream
      expect(dreams.size).to eq(2)
      expect(report.dig(:activity, :learning_goal)).to include(question: proposal[:question], status: :prepared)
      expect(report).to include(observations: 1, preferences: {}, concepts: [], pursuits: [])
    end

    it 'never turns a firm direct preference into a clarification' do
      turns[:pattern][:interpretation][:concepts].first[:confidence] = 0.95
      submit(text: statement, id: 'firm', thread: 'concert')
      expect(report[:concepts].first).to include(source: 'explicit')
      expect(report[:hypotheses]).to be_empty
      preview = described_class.mind.dream_context(identity: person, context_key: 'global')
      expect(preview).not_to have_key(:inquiry)
      expect(report.dig(:activity, :learning_goal)).to be_nil
    end
  end

  [0.65, 0.89].each do |confidence|
    it "selects one exact source despite a newer independent observation at #{confidence} confidence" do
      submit(text: turns[:pattern][:human], id: 'first', thread: 'concert')
      other_observation(confidence: confidence)
      expect(report[:hypotheses].size).to eq(2)
      subject = report[:hypotheses].find { |item| item[:topic] == 'cañas del oboe' }
      dream
      expect(dreams.first.first.dig(:current, :hypotheses)).to contain_exactly(include('cañas del oboe'))
      restart
      expect(report.dig(:activity, :learning_goal, :concept_id)).to eq(subject[:id])
      expect(offer[:partner_context_items]).to contain_exactly(hash_including(text: proposal[:question]))
      expect(report[:hypotheses].size).to eq(2)
    end
  end

  it 'keeps ordinary narration without proposing a learning goal when its byte limit is zero' do
    limits = { agentic: { language: { narrator: { dream_inquiry_bytes: 0 } } } }
    plain_replies << narrative
    Legion::Settings.with_overlay(extensions: limits) do
      learn
      expect(dreams.size).to eq(1)
      expect(described_class.dream_history(identity: person)[:entries].first[:narrative]).to eq(narrative)
      expect(dreams.first.last[:schema]).to be_nil
    end
    expect(report.dig(:activity, :learning_goal)).to be_nil
  end

  it 'earns a testable question through the normal dream and chooses it only for the next relevant turn' do
    event = learn.dig(:results, :dream_narration)
    expect(event).to include(success: true)
    expect(event).not_to have_key(:inquiry)
    expect(dreams.first.first.dig(:current, :hypotheses).size).to eq(1)
    hypothesis = report[:hypotheses].first
    goal = report.dig(:activity, :learning_goal)
    expect(goal).to eq(proposal.merge(status: :prepared, concept_id: hypothesis[:id], method: :clarification,
                                      evidence_count: 1, next_action: :ask_on_relevant_turn))
    expect(report).to include(observations: 1, concepts: [], goals: [], pursuits: [])
    expect(report(project: 'other').dig(:activity, :learning_goal)).to be_nil
    expect(report(user: 'another').dig(:activity, :learning_goal)).to be_nil
    restart
    dream
    expect(dreams.size).to eq(1)
    expect(report.dig(:activity, :learning_goal)).to eq(goal)
    submit(text: turns[:dinner][:human], id: 'aside', thread: 'dinner')
    expect(advice(id: 'aside', thread: 'dinner').to_s).not_to include(proposal[:question])
    advisory = offer
    expect(advisory[:partner_context_items]).to contain_exactly(
      hash_including(kind: 'clarification', text: proposal[:question])
    )
    expect(advisory[:selected].to_s).not_to include(proposal[:question])
    expect(dreams.size).to eq(1)
    expect(report[:hypotheses]).to eq([hypothesis])
    expect(report.dig(:activity, :learning_goal, :status)).to eq(:prepared)
  end

  it 'matches the live proposal and wording exactly without another model call' do
    learn
    restart
    advisory = offer
    item = advisory.dig(:partner_context_items, 0)
    selection = advisory.dig(:selected, :adjustments).find { |row| row[:adjustment_id] == item[:id] }
    probe = { identity: person, advisory_id: advisory[:advisory_id], conversation_id: 'concert', context_key: 'global',
              selection: selection, text: item[:text] }
    match = Legion::Gaia::ResponseAttribution.method(:inquiry_selected?)
    before = requests.size
    expect(match.call(**probe)).to be(true)
    [{ text: '¿Qué quieres?' }, { identity: 'other' }, { context_key: 'other' }, { conversation_id: 'later' },
     { advisory_id: 'elsewhere' }, { selection: selection.merge(fact_id: 'other') }].each do |change|
      expect(match.call(**probe, **change)).to be(false)
    end
    expect(deliver(advisory: advisory)).to include(durable: true)
    expect(match.call(**probe)).to be(false)
    expect(requests.size).to eq(before)
    expect(report.dig(:activity, :learning_goal)).to include(status: :asked, next_action: :await_reply)
    expect(report).to include(concepts: [], pursuits: [])
  end

  it 'offers only the exact line to the installed LLM on a plain response for this owner' do
    learn
    restart
    advisory = offer
    project = Legion::LLM::Inference::EnrichmentInjector.method(:gaia_projection)
    scope = { identity: person, conversation_id: 'concert', context_key: 'global' }
    prompt = project.call(advisory: advisory, plain_text: true, **scope)
    expect(prompt.dig(:visible_prompt, :text)).to eq(proposal[:question])
    if prompt[:turn_block]
      expect(prompt[:turn_block].text.lines.last).to eq(proposal[:question])
      expect(prompt[:content]).not_to include(proposal[:question])
      expect(prompt[:replay_block]&.text.to_s).not_to include(proposal[:question])
    else
      # Released LLM clients predating turn blocks render a single prompt.
      expect(prompt[:content].lines.last).to eq(proposal[:question])
    end
    expect(prompt[:content]).not_to include(proposal[:countercheck], proposal[:objective])
    expect(project.call(advisory: advisory, **scope)&.dig(:visible_prompt)).to be_nil
    forged = advisory.fetch(:partner_context_items).map { |item| item.merge(text: '¿Qué hora es?') }
    altered = advisory.merge(partner_context_items: forged)
    expect(project.call(advisory: altered, plain_text: true, **scope)&.dig(:visible_prompt)).to be_nil
  end

  it 'links the delivered question after restart and waits for evidence beyond a short affirmative' do
    learn
    expect(deliver(advisory: offer)).to include(durable: true)
    restart
    submit(text: 'Sí.', id: 'wrong', thread: 'elsewhere', in_reply_to: 'answer')
    expect(requests.last).not_to have_key(:clarification)
    submit(text: 'Sí.', id: 'follow-up', thread: 'concert', in_reply_to: 'answer')
    linked = requests.select { |row| row[:clarification] }
    expect(linked.first[:clarification]).to include(question: proposal[:question])
    expect(report.dig(:activity, :learning_goal)).to include(status: :asked)
    expect(report).to include(concepts: [], pursuits: [])
    submit(text: substantive_reply, id: 'detail', thread: 'concert', in_reply_to: 'answer')
    expect(report.dig(:activity, :learning_goal)).to include(status: :awaiting_evidence,
                                                             next_action: :check_independent_observation)
    expect(report).to include(concepts: [], pursuits: [])
    submit(text: turns[:echo][:human], id: 'support', thread: 'another-concert')
    expect(report.dig(:activity, :learning_goal)).to be_nil
    expect(report[:hypotheses]).to be_empty
    expect(report[:concepts].first[:evidence_ids].size).to eq(2)
  end

  [[1, true], [2, true], [1, false]].each do |limit, rotate|
    it "keeps a linked answer pending independent evidence with history limit #{limit}, rotation #{rotate}" do
      settings = { agentic: { language: { narrator: { dream_history_limit: limit } } } }
      Legion::Settings.with_overlay(extensions: settings) do
        answer_inquiry(rotate: rotate)
        goal = report.dig(:activity, :learning_goal)
        expect(goal).to include(status: :awaiting_evidence, next_action: :check_independent_observation,
                                question: proposal[:question], evidence_count: 1)
        plain_replies << 'Examinemos las alternativas pendientes de las cañas.'
        dream
        restart
        entries = described_class.dream_history(identity: person)[:entries]
        expect(entries.last[:narrative]).to include('alternativas pendientes')
        replay = described_class.observe_turn(identity: person, content: substantive_reply, conversation_id: 'concert',
                                              exchange_id: 'detail', in_reply_to: 'answer')
        expect(replay).to include(observed: false, reason: :duplicate)
        expect(report.dig(:activity, :learning_goal)).to eq(goal)
        expect(report).to include(observations: 3, concepts: [], pursuits: [])
        submit(text: turns[:echo][:human], id: 'support', thread: 'another-concert')
        restart
        expect(report.dig(:activity, :learning_goal)).to be_nil
        expect(report[:concepts].first[:evidence_ids].size).to eq(2)
      end
    end
  end

  it 'discards the answered inquiry when a new review disables question retention' do
    Legion::Settings.with_overlay(extensions: { agentic: { language: { narrator: { dream_history_limit: 1 } } } }) do
      answer_inquiry
      expect(report.dig(:activity, :learning_goal, :status)).to eq(:awaiting_evidence)
      Legion::Settings.with_overlay(extensions: { agentic: { language: { narrator: { dream_inquiry_bytes: 0 } } } }) do
        plain_replies << 'Examinemos las alternativas pendientes de las cañas.'
        dream
        restart
        expect(report.dig(:activity, :learning_goal)).to be_nil
      end
      expect(report.dig(:activity, :learning_goal)).to be_nil
    end
  end

  it 'withdraws the outstanding check and its text when the owner forgets the source after answering' do
    answer_inquiry
    goal = report.dig(:activity, :learning_goal)
    result = described_class.record_concept_feedback(identity: person, concept_id: goal.fetch(:concept_id),
                                                     evidence_id: 'remove', outcome: 'forgotten', confirm: true)
    expect(result).to include(recorded: true)
    restart
    expect(report.dig(:activity, :learning_goal)).to be_nil
    expect(report[:hypotheses]).to be_empty
    snapshots = Legion::Data::Model::Local::Gaia::Mind.on(database: db).select_map(:snapshot)
    expect(snapshots.join).not_to include(proposal[:question])
  end

  it 'keeps one delivered question answerable after the narration rotates out of a one-review window' do
    settings = { agentic: { language: { narrator: { dream_history_limit: 1 } } } }
    Legion::Settings.with_overlay(extensions: settings) do
      learn
      expect(deliver(advisory: offer)).to include(durable: true)
      restart
      replacement = 'Otra posibilidad es guardar un repuesto en la sala.'
      plain_replies << replacement
      dream
      restart
      entries = described_class.dream_history(identity: person)[:entries]
      expect(entries.map { |row| row[:narrative] }).to eq([replacement])
      expect(report.dig(:activity, :learning_goal)).to include(status: :asked, question: proposal[:question])

      submit(text: 'No.', id: 'aged', thread: 'concert', in_reply_to: 'answer')
      expect(requests.find { |input| input[:clarification] }[:clarification]).to include(question: proposal[:question])
      expect(report.dig(:activity, :learning_goal)).to be_nil
      expect(report).to include(concepts: [], pursuits: [])
    end
  end

  it 'retires an unanswered question when the receipt needed for linking has expired' do
    ledger = Legion::Gaia::ResponseAttribution
    policy = { learning: { attribution: { max_recent_receipts: 1 } } }
    Legion::Settings.with_overlay(gaia: policy) do
      learn
      advisory = offer
      expect(deliver(advisory: advisory)).to include(durable: true)
      other = { identity: person, advisory_id: 'other-reply' }
      expect(ledger.register_advisory(**other, conversation_id: 'new', exchange_id: 'new',
                                               selected: { adjustment_ids: ['note'] })).to include(registered: true)
      applied = { adjustment_ids: ['note'], delivery_status: :returned }
      expect(ledger.record_applied(**other, applied: applied, store: Legion::Apollo::Local)).to include(durable: true)
      expect(ledger.question_retired?(identity: person, advisory_id: advisory[:advisory_id])).to be(true)
      restart
      submit(text: 'No.', id: 'retired', thread: 'concert', in_reply_to: 'answer')
      expect(requests.filter_map { |input| input[:clarification] }).to be_empty
      expect(report.dig(:activity, :learning_goal)).to be_nil
      store = Legion::Gaia::Mind::Store.new(database: db, agent_id: agent)
      expect(store.read(identity: person)[:contexts].first.keys).not_to include(:question, :question_receipt)
    end
  end

  it 'retires a refused question after restart and never asks it on another turn' do
    learn
    expect(deliver(advisory: offer)).to include(durable: true)
    submit(text: 'No.', id: 'decline', thread: 'concert', in_reply_to: 'answer')
    restart
    expect(report.dig(:activity, :learning_goal)).to be_nil
    expect(report).to include(concepts: [], pursuits: [])
    submit(text: related, id: 'again', thread: 'concert')
    expect(advice(id: 'again', thread: 'concert').to_s).not_to include(proposal[:question])
  end

  it 'releases a delivery when new evidence for the same tentative concept supersedes the question' do
    settings = { agentic: { memory: { partner_knowledge: { support_count: 3 } } } }
    Legion::Settings.with_overlay(extensions: settings) do
      learn
      id = report[:hypotheses].first[:id]
      expect(deliver(advisory: offer)).to include(durable: true)
      restart
      submit(text: turns[:echo][:human], id: 'support', thread: 'another-concert')
      expect(report[:hypotheses].first).to include(id: id, reason: 'needs_confirmation')
      expect(report[:hypotheses].first[:evidence_ids].size).to eq(2)
      expect(report.dig(:activity, :learning_goal)).to be_nil
      store = Legion::Gaia::Mind::Store.new(database: db, agent_id: agent)
      expect(store.read(identity: person)[:contexts].first.keys).not_to include(:question, :question_receipt)
    end
  end

  it 'respects a tighter narration budget or an opt-out before delivering an earlier proposal' do
    learn
    advisory = offer
    limits = { agentic: { language: { narrator: { dream_inquiry_bytes: 8 } } } }
    Legion::Settings.with_overlay(extensions: limits) do
      expect(report.dig(:activity, :learning_goal)).to be_nil
      expect(deliver(advisory: advisory)).to include(recorded: false)
    end
    Legion::Settings.with_overlay(gaia: { learning: { ask_for_confirmation: false } }) do
      expect(report.dig(:activity, :learning_goal)).to be_nil
    end
  end

  it 'does not accept a stale answer when the owner corrects the underlying interpretation' do
    learn
    advisory = offer
    id = report[:hypotheses].first[:id]
    correction = described_class.record_concept_feedback(
      identity: person, concept_id: id, evidence_id: 'edit', outcome: 'corrected',
      replacement: 'Una lista para comparar partituras del ensayo.'
    )
    expect(correction).to include(recorded: true)
    expect(deliver(advisory: advisory)).to include(recorded: false)
    restart
    expect(report.dig(:activity, :learning_goal)).to be_nil
    expect(report[:concepts].first[:value]).to include('partituras')
    expect(described_class.dream_history(identity: person)[:entries]).to be_empty
  end

  it 'suspends the question during a withdrawal hold and erases the derived proposal with its source' do
    learn
    id = report[:hypotheses].first[:id]
    turns[:withdraw][:interpretation][:concepts].select! { |concept| concept[:ref] == 'p1' }
    submit(text: turns[:withdraw][:human], thread: 'concert', id: 'hold')
    restart
    expect(report[:hypotheses].first).to include(forget_pending: true)
    expect(report.dig(:activity, :learning_goal)).to be_nil
    expect(described_class.dream_history(identity: person)).to include(reason: :confirmation_required)
    forgotten = described_class.record_concept_feedback(
      identity: person, concept_id: id, evidence_id: 'remove', outcome: 'forgotten', confirm: true
    )
    expect(forgotten).to include(recorded: true)
    restart
    expect(report[:hypotheses]).to be_empty
    snapshots = Legion::Data::Model::Local::Gaia::Mind.on(database: db).select_map(:snapshot)
    expect(snapshots.join).not_to include(proposal[:question])
  end

  it 'cannot restore the question for an erased owner' do
    learn
    expect(described_class.erase_private_mind!(identity: person)).to include(erased: true)
    restart
    expect(report.dig(:activity, :learning_goal)).to be_nil
    expect(described_class.dream_history(identity: person)[:entries]).to be_empty
  end

  it 'withholds a proposal from a weak single source' do
    turns[:pattern][:interpretation][:concepts].first[:confidence] = 0.65
    learn
    expect(report.dig(:activity, :learning_goal)).to be_nil
  end

  it 'keeps a natural question that names one part of the topic and the rehearsal' do
    proposal[:question] = '¿Quién revisa las cañas antes de salir al ensayo?'
    learn
    expect(report.dig(:activity, :learning_goal)).to include(question: proposal[:question], status: :prepared)
    restart
    items = offer.fetch(:partner_context_items)
    expect(items).to include(hash_including(kind: 'clarification', text: proposal[:question]))
    expect(dreams.size).to eq(1)
    expect(report[:concepts]).to be_empty
  end

  ['¿Qué te parecen las cañas de bambú del jardín?',
   '¿Qué instrumentos y atril llevarás a otra sala?'].each do |question|
    it "withholds a question on a different subject despite shared wording in #{question}" do
      proposal[:question] = question
      learn
      expect(report.dig(:activity, :learning_goal)).to be_nil
      expect(described_class.dream_history(identity: person)[:entries].first[:narrative]).to eq(narrative)
      restart
      expect(report.dig(:activity, :learning_goal)).to be_nil
      expect(Legion::JSON.dump(offer)).not_to include(question)
      expect(dreams.size).to eq(1)
      expect(report[:concepts]).to be_empty
    end
  end

  it 'rejects invalid inquiry text without discarding legitimate narration' do
    proposal[:question] = proposal[:objective]
    learn
    expect(report.dig(:activity, :learning_goal)).to be_nil
    expect(described_class.dream_history(identity: person)[:entries].first[:narrative]).to eq(narrative)
  end

  it 'rejects stale work when the owner dismisses the hypothesis while Language is reasoning' do
    during_review << lambda do
      id = report[:hypotheses].first[:id]
      result = described_class.record_concept_feedback(
        identity: person, concept_id: id, evidence_id: 'during', outcome: 'rejected'
      )
      expect(result).to include(recorded: true)
    end
    learn
    expect(during_review).to be_empty
    restart
    expect(report.dig(:activity, :learning_goal)).to be_nil
    expect(report[:hypotheses]).to be_empty
    expect(described_class.dream_history(identity: person)[:entries]).to be_empty
  end
end
