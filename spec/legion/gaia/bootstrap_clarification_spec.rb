# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'owner onboarding and delivered questions' do
  include_context 'a verified GAIA partnership'

  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:requests) { [] }
  let(:answers) { {} }
  let(:rehearsal) do
    path = File.expand_path('../../../examples/conversations/rehearsal.json', __dir__)
    Legion::JSON.load(File.read(path)).fetch(:turns).fetch(:pattern)
  end
  let(:need) { 'I need a reliable irrigation calendar for the orchard every season.' }
  let(:inventory) { 'I need a reliable harvest inventory for the orchard every season.' }
  let(:document) { 'Irrigation calendar. Private valve label 314.' }

  def input(id:, text:, owner: person, thread: 'thread', **)
    result = described_class.observe_turn(identity: owner, conversation_id: thread, exchange_id: id,
                                          content: text, **)
    expect(result).to include(observed: true)
    advice(id: id, thread: thread, user: owner)
  end

  def prompt(offer:)
    entries = Array(offer[:partner_context_items]).select do |item|
      Legion::Gaia::VisibleGrowth::PROMPTS.key?(item[:kind])
    end
    expect(entries.size).to be <= 1
    entries.first
  end

  def deliver(offer:, id:, response: 'reply', owner: person, thread: 'thread', **overrides)
    visible = prompt(offer: offer).fetch(:id)
    applied = { adjustment_ids: [visible], visible_adjustment_ids: [visible], conversation_id: thread,
                exchange_id: id, context_key: offer.dig(:selected, :context_key), response_id: response,
                delivery_status: :sent }
    described_class.record_response_applied(advisory_id: offer.fetch(:advisory_id), identity: owner,
                                            applied: applied.merge(overrides))
  end

  def context(owner: person, project: nil)
    key = project ? store.digest(parts: ['project', project]) : 'global'
    store.read(identity: owner).fetch(:contexts).find { |row| row[:key] == key }
  end

  def current?(offer:, id:)
    described_class.advisory_current?(advisory_id: offer.fetch(:advisory_id), identity: person,
                                      conversation_id: 'thread', exchange_id: id,
                                      context_key: offer.dig(:selected, :context_key))
  end

  it 'notices each real personal transition, with no credit for preparing or failing to deliver a line' do
    policy = { coldstart: { imprint_entropy_baseline: 1, imprint_ramp_length: 1 } }
    Legion::Settings.with_overlay(extensions: policy) do
      expect(prompt(offer: advice(id: 'absent'))).to be_nil
      expect(store.read(identity: person)).to be_nil
      offer = input(id: 'first', text: 'Can you help me plan?')
      expect(prompt(offer: offer)).to include(kind: 'onboarding')
      expect(current?(offer: offer, id: 'first')).to be(true)
      expect(deliver(offer: offer, id: 'first', visible_adjustment_ids: [])).to include(recorded: false)
      expect(deliver(offer: offer, id: 'first', visible_adjustment_ids: ['forged'])).to include(recorded: false)
      expect(deliver(offer: offer, id: 'first', delivery_status: :interrupted)).to include(recorded: false)
      expect(deliver(offer: offer, id: 'first', owner: 'other')).to include(recorded: false)
      expect(store.read(identity: person)[:growth]).to include(kind: 'onboarding', delivered: false)
      expect(deliver(offer: offer, id: 'first')).to include(recorded: true, durable: true)
      expect(store.read(identity: person)[:growth]).to include(delivered: true)
      restart
      expect(prompt(offer: advice(id: 'first'))).to be_nil
      expect(report[:observations]).to eq(1)
      graduation = input(id: 'second', text: 'How does this plan look?')
      expect(prompt(offer: graduation)).to include(kind: 'graduation')
      expect(deliver(offer: graduation, id: 'second', response: 'second-wire')).to include(durable: true)
      restart
      expect(prompt(offer: input(id: 'third', text: 'Another question.'))).to be_nil
      expect(store.read(identity: person)[:growth]).to include(kind: 'graduation', delivered: true)
      fresh = input(id: 'first', owner: 'other', text: 'Can you help me plan?')
      expect(prompt(offer: fresh)).to include(kind: 'onboarding')
      expect(report(user: 'other')[:imprint]).to include(observations_count: 1, active: true)
      expect(report[:imprint]).to include(observations_count: 3, active: false)
    end
  end

  it 'honors a live opt-out and rejects a delayed receipt after a newer accepted input' do
    offer = input(id: 'first', text: 'Help me plan.')
    Legion::Settings.with_overlay(gaia: { learning: { show_milestones: false } }) do
      expect(current?(offer: offer, id: 'first')).to be(false)
      expect(deliver(offer: offer, id: 'first')).to include(recorded: false, reason: :stale_prompt)
      other = input(id: 'first', owner: 'other', text: 'Help me plan.')
      expect(prompt(offer: other)).to be_nil
    end
    input(id: 'next', thread: 'another', text: 'Another question.')
    expect(deliver(offer: offer, id: 'first')).to include(recorded: false, reason: :stale_prompt)
    expect(store.read(identity: person)[:growth]).to include(delivered: false)
    expect(prompt(offer: input(id: 'next', owner: 'other', text: 'Another question.'))).to be_nil
  end

  it 'recovers a failed journal write before crediting a visible notice and never consumes it twice' do
    offer = input(id: 'first', text: 'Help me plan.')
    allow(Legion::Gaia::TrackerPersistence).to receive(:write_entry).and_return(false)
    expect(deliver(offer: offer, id: 'first')).to include(recorded: false, durable: false)
    expect(store.read(identity: person)[:growth]).to include(delivered: false)
    allow(Legion::Gaia::TrackerPersistence).to receive(:write_entry).and_call_original
    expect(deliver(offer: offer, id: 'first')).to include(recorded: false)
    expect(store.read(identity: person)[:growth]).to include(delivered: true)
    restart
    expect(store.read(identity: person)[:growth]).to include(delivered: true)
    expect(report[:observations]).to eq(1)
  end

  context 'when a delivered suggestion changes a real behavioral tier' do
    around do |example|
      policy = { synapse: { confidence: { autonomy_thresholds: { transform: 0.71 } } } }
      Legion::Settings.with_overlay(extensions: policy) { example.run }
    end

    def earn_notice
      Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
      habit = Legion::Gaia::BehavioralSynapse.crystallize(
        identity: person, domain: 'tone', directive: 'Be direct', origin: 'explicit'
      )
      offer = input(id: 'earn', text: 'Review this release.')
      applied = { conversation_id: 'thread', exchange_id: 'earn', response_id: 'original',
                  context_key: offer.dig(:selected, :context_key),
                  delivery_status: :sent, behavioral_synapse_ids: [habit[:id]] }
      expect(described_class.record_response_applied(identity: person, advisory_id: offer[:advisory_id],
                                                     applied: applied)).to include(durable: true)
      input(id: 'feedback', text: 'That was helpful.', in_reply_to: 'original')
    end

    it 'retains one pending notice through cancellation, omission and restart until its own visible delivery' do
      offer = earn_notice
      expect(prompt(offer: offer)).to include(kind: 'growth', text: Legion::Gaia::VisibleGrowth::ADJUSTED)
      expect(deliver(offer: offer, id: 'feedback', delivery_status: :interrupted)).to include(recorded: false)
      expect(described_class.drain_growth_frames(identity: 'other', conversation_id: 'thread')).to be_empty
      expect(described_class.drain_growth_frames(identity: person, conversation_id: 'elsewhere')).to be_empty
      expect(described_class.drain_growth_frames(identity: person, conversation_id: 'thread',
                                                 context_key: 'other')).to be_empty
      retry_offer = advice(id: 'feedback', thread: 'thread')
      expect(prompt(offer: retry_offer)[:text]).to eq(prompt(offer: offer)[:text])
      ordinary = retry_offer[:selected][:adjustments].find { |row| row[:field] == :system_prompt }
      expect(deliver(offer: retry_offer, id: 'feedback', visible_adjustment_ids: [],
                     adjustment_ids: [ordinary.fetch(:adjustment_id)])).to include(durable: true)
      restart
      later = input(id: 'later', text: 'What is the next step?')
      expect(prompt(offer: later)).to include(kind: 'growth')
      expect(deliver(offer: later, id: 'later', response: 'final')).to include(durable: true)
      expect(deliver(offer: later, id: 'later', response: 'final')).to include(recorded: false)
      restart
      expect(prompt(offer: input(id: 'after', text: 'One more question.'))).to be_nil
    end

    it 'withdraws a pending notice when the behavior changes again' do
      offer = earn_notice
      expect(current?(offer: offer, id: 'feedback')).to be(true)
      Legion::Gaia::BehavioralSynapse.crystallize(
        identity: person, domain: 'tone', directive: 'Use a gentle tone', origin: 'explicit'
      )
      expect(current?(offer: offer, id: 'feedback')).to be(false)
      expect(deliver(offer: offer, id: 'feedback')).to include(recorded: false)
      expect(prompt(offer: input(id: 'next', text: 'Can you help?'))).to be_nil
    end
  end

  context 'with ordinary interpretation and independent review' do
    before do
      allow(Legion::LLM).to receive(:started?).and_return(true)
      allow(Legion::LLM).to receive(:chat) do |messages:, **|
        expect(db.in_transaction?).to be(false)
        input = Legion::JSON.load(messages.first.fetch(:content))
        requests << input
        narration(text: Legion::JSON.dump(model_result(request: input)))
      end
    end

    def model_result(request:)
      if request[:candidates]
        return { checks: request[:candidates].map do |entry|
          { ref: entry[:ref], supported: entry[:group] != 'clarification' || answers[:review] != false }
        end }
      end

      text = request[:human]
      if text == rehearsal[:human]
        return rehearsal.fetch(:interpretation).merge(direction: { check: '', countercheck: '', evidence: '', ref: '' })
      end

      base = { domain: 'general', topic: '', cues: [], relevant_ids: [], preferences: [], signals: [], concepts: [] }
      if text == need
        concept = { kind: 'need', scope: 'standing', action: 'assert', topic: 'irrigation calendar',
                    value: 'Seasonal orchard irrigation calendar', ref: '', cues: ['irrigation calendar'],
                    source: 'explicit', confidence: 0.99, evidence: text,
                    evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
                    review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
        return base.merge(topic: 'orchard', cues: ['orchard'], concepts: [concept],
                          direction: { check: '', countercheck: '', evidence: '', ref: '' })
      end
      if text == inventory
        concept = { kind: 'need', scope: 'standing', action: 'assert', topic: 'harvest inventory',
                    value: 'Seasonal orchard harvest inventory', ref: '', cues: ['harvest inventory'],
                    source: 'explicit', confidence: 0.99, evidence: text,
                    evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
                    review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
        refs = request.fetch(:prior).select { |row| row[:kind] == 'need' && row[:topic] == concept[:topic] }
        return base.merge(topic: 'orchard', cues: ['orchard'], concepts: [concept],
                          relevant_ids: refs.map { |row| row[:ref] },
                          direction: { check: '', countercheck: '', evidence: '', ref: '' })
      end
      return base unless answers.key?(text)

      ref = request.dig(:clarification, :ref) || 'p1'
      base.merge(clarification: { ref: ref, answer: answers.fetch(text), confidence: 0.99, evidence: text })
    end

    def approve(owner: person, project: nil, content: document)
      approval = described_class.approve_reference(identity: owner, project: project, approved: true,
                                                   content:, sha256: Digest::SHA256.hexdigest(content))
      expect(approval).to include(approved: true)
      approval.fetch(:document_id)
    end

    it 'replays the acknowledged question once if processing stopped between journal and Mind writes' do
      offer = input(id: 'first', text: rehearsal[:human])
      allow(described_class.mind).to receive(:record_exposure).and_raise(IOError, 'interrupted after receipt')
      expect(deliver(offer: offer, id: 'first')).to include(recorded: false, reason: :receipt_failed)
      expect(context[:question]).to be_nil
      expect(Legion::Gaia::ResponseAttribution.status_for(identity: person)).to include(pending: 1)
      restart
      expect(context[:question]).to include(decision: 'hypothesis')
      expect(context[:clarifications]).to contain_exactly(hash_including(event: 'asked'))
      snapshot = context[:question]
      restart
      expect(context[:question]).to eq(snapshot)
      expect(context[:clarifications]).to contain_exactly(hash_including(event: 'asked'))
      expect(report[:observations]).to eq(1)
    end

    it 'uses matched, current support only for the authenticated project and never discloses a document' do
      document_id = approve(project: 'orchard')
      offer = input(id: 'start', text: need, project: 'orchard')
      expect(prompt(offer: offer))
        .to include(kind: 'clarification', text: Legion::Gaia::VisibleGrowth::REFERENCE_QUESTION)
      expect(current?(offer: offer, id: 'start')).to be(true)
      other = input(id: 'peer', text: need, project: 'orchard', owner: 'peer')
      unrelated = input(id: 'home', text: need)
      expect(prompt(offer: other)).not_to include(kind: 'clarification')
      expect(prompt(offer: unrelated)).to be_nil
      expect(report(project: 'orchard')[:observations]).to eq(2)
      expect(report(project: 'orchard', user: 'peer')[:observations]).to eq(1)
      exposed = Legion::JSON.dump([offer, requests, context(project: 'orchard')[:question]])
      expect(exposed).not_to include(document_id, 'Private valve label')
    end

    %w[confirmed declined].each do |outcome|
      it "uses only the reviewed #{outcome} reference choice on the next decision" do
        approve
        offer = input(id: 'start', text: need)
        expect(prompt(offer: offer)).to include(text: Legion::Gaia::VisibleGrowth::REFERENCE_QUESTION)
        expect(deliver(offer: offer, id: 'start')).to include(durable: true)
        expect(context[:question]).to include(decision: 'reference')
        expect(context[:reference_choice]).to be_nil
        text = outcome == 'confirmed' ? 'Sí, consúltalo.' : 'No, gracias.'
        answers[text] = outcome
        input(id: 'answer', text: text, in_reply_to: 'reply')
        expect(context[:question]).to be_nil
        expect(context[:reference_choice]).to include(use_reference: outcome == 'confirmed')
        expected = outcome == 'confirmed' ? :review_reference : :prepare_locally
        decision = described_class.decide(identity: person, task: 'irrigation calendar')
        expect(decision).to include(status: :chosen, next_action: expected)
        expect(report[:observations]).to eq(2)
        expect(report[:concepts].first[:evidence_ids].size).to eq(1)
      end
    end

    def decline_references
      approve
      second = approve(content: 'Irrigation calendar. Check the harvest inventory before watering the west plot.')
      offer = input(id: 'start', text: need)
      expect(prompt(offer: offer)).to include(text: Legion::Gaia::VisibleGrowth::REFERENCE_QUESTION)
      expect(deliver(offer: offer, id: 'start')).to include(durable: true)
      text = 'No, please prepare it without either document.'
      answers[text] = 'declined'
      input(id: 'answer', text: text, in_reply_to: 'reply')
      second
    end

    it 'keeps a reviewed refusal on the surviving source across limits, revocation and restart' do
      second = decline_references
      goal = report.fetch(:selected_pursuit).fetch(:id)
      decision = -> { described_class.decide(identity: person, task: 'irrigation calendar') }
      local = { status: :chosen, goal_id: goal, next_action: :prepare_locally }
      expect(decision.call).to include(local)
      Legion::Settings.with_overlay(extensions: { coldstart: { max_candidates: 1 } }) do
        expect(decision.call).to include(local)
      end
      expect(described_class.revoke_reference!(identity: person, document_id: second)).to include(revoked: true)
      expect(decision.call).to include(local)
      restart
      approve
      expect(decision.call).to include(local)
      approve(content: 'Harvest inventory for the west plot.')
      expect(decision.call).to include(local)
      fresh = approve(content: 'Irrigation calendar. Run the humidity check on Fridays.')
      expect(decision.call).to include(goal_id: goal, next_action: :review_reference)
      expect(described_class.revoke_reference!(identity: person, document_id: fresh)).to include(revoked: true)
      expect(decision.call).to include(local)
      expect(report).to include(observations: 2, preferences: {})
      expect(report.fetch(:selected_pursuit)).to include(attempts: 0, verified: false)
    end

    it 'keeps a refusal scoped to the original need while allowing an explicit correction' do
      decline_references
      old = report.fetch(:concepts).first.fetch(:id)
      approve(project: 'orchard')
      input(id: 'project', text: need, project: 'orchard')
      query = { identity: person, task: 'irrigation calendar' }
      expect(described_class.decide(**query, project: 'orchard')).to include(next_action: :review_reference)
      expect(described_class.decide(**query)).to include(next_action: :prepare_locally)
      result = described_class.record_concept_feedback(identity: person, concept_id: old, outcome: 'corrected',
                                                       evidence_id: 'replace', replacement: 'Consult it weekly.')
      expect(result).to include(recorded: true)
      expect(report.fetch(:concepts).first.fetch(:id)).not_to eq(old)
      expect(described_class.decide(**query)).to include(next_action: :review_reference)
    end

    def accept_inventory_reference
      input(id: 'inventory', text: inventory, thread: 'new')
      input(id: 'style', text: 'I prefer concise answers.', thread: 'style')
      offer = input(id: 'second', text: inventory, thread: 'follow-up')
      expect(prompt(offer: offer)).to include(text: Legion::Gaia::VisibleGrowth::REFERENCE_QUESTION)
      expect(deliver(offer:, id: 'second', thread: 'follow-up', response: 'second-reply')).to include(durable: true)
      text = 'Yes, use that material for the harvest inventory.'
      answers[text] = 'confirmed'
      input(id: 'accept', text:, thread: 'follow-up', in_reply_to: 'second-reply')
      expect(requests.filter_map { |row| row.dig(:clarification, :decision) }).to eq(%w[reference reference])
      second = described_class.decide(identity: person, task: 'harvest inventory')
      expect(second).to include(next_action: :review_reference)
      result = described_class.record_goal_feedback(identity: person, goal_id: second.fetch(:goal_id),
                                                    outcome: 'cancelled', evidence_id: 'retire-inventory')
      expect(result).to include(recorded: true)
      original = described_class.decide(identity: person, task: 'irrigation calendar')
      expect(original).to include(next_action: :prepare_locally)
    end

    it 'can accept the same document for a different need without removing the first refusal' do
      now = Time.now.utc
      allow(Time).to receive(:now) { now }
      decline_references
      now += 86_401
      accept_inventory_reference
    end

    %w[confirmed declined].each do |outcome|
      it "retains both earlier refusals after a later source is #{outcome} for the same need" do
        # Let the first question age out without manufacturing a second receipt.
        stub_const('Legion::Extensions::Agentic::Social::Initiative::MAX_HISTORY', 1)
        now = Time.now.utc
        allow(Time).to receive(:now) { now }
        decline_references
        now += 86_401
        accept_inventory_reference
        now += 86_401
        third = approve(content: 'Irrigation calendar. Check humidity at the orchard gate.')
        offer = input(id: 'later', text: need, thread: 'later')
        expect(prompt(offer: offer)).to include(text: Legion::Gaia::VisibleGrowth::REFERENCE_QUESTION)
        expect(deliver(offer:, id: 'later', thread: 'later', response: 'last-reply')).to include(durable: true)
        text = outcome == 'confirmed' ? 'Yes, use this guide.' : 'No, skip this guide too.'
        answers[text] = outcome
        input(id: 'later-choice', text:, thread: 'later', in_reply_to: 'last-reply')
        expect(requests.count { |row| row.dig(:clarification, :decision) == 'reference' }).to eq(3)
        decision = -> { described_class.decide(identity: person, task: 'irrigation calendar') }
        expected = outcome == 'confirmed' ? :review_reference : :prepare_locally
        expect(decision.call).to include(next_action: expected)
        expect(described_class.revoke_reference!(identity: person, document_id: third)).to include(revoked: true)
        Legion::Settings.with_overlay(extensions: { coldstart: { max_candidates: 1 } }) do
          expect(decision.call).to include(next_action: :prepare_locally)
        end
        restart
        approve
        expect(decision.call).to include(next_action: :prepare_locally)
      end
    end

    it 'rejects a stale proposal and an obsolete wire reply when approval changes, then frees the next question' do
      now = Time.now.utc
      allow(Time).to receive(:now) { now }
      id = approve
      stale = input(id: 'first', text: need)
      expect(current?(offer: stale, id: 'first')).to be(true)
      expect(described_class.revoke_reference!(identity: person, document_id: id)).to include(revoked: true)
      expect(current?(offer: stale, id: 'first')).to be(false)
      expect(deliver(offer: stale, id: 'first')).to include(recorded: false)
      approve
      expect(current?(offer: stale, id: 'first')).to be(false)
      latest = advice(id: 'first', thread: 'thread')
      expect(deliver(offer: latest, id: 'first')).to include(durable: true)
      expect(context[:question]).to include(decision: 'reference')
      expect(described_class.revoke_reference!(identity: person, document_id: id)).to include(revoked: true)
      restart
      approve
      text = 'Sí, consúltalo.'
      answers[text] = 'confirmed'
      input(id: 'late', text: text, in_reply_to: 'reply')
      expect(requests.filter_map { |request| request[:clarification] }).to be_empty
      expect(context.values_at(:question, :reference_choice)).to eq([nil, nil])
      now += 86_401
      other = input(id: 'later', text: rehearsal[:human])
      expect(prompt(offer: other)).to include(text: Legion::Gaia::VisibleGrowth::NEED_QUESTION)
    end

    it 'keeps an unanswered question scoped, rejects unrelated text and lets a reviewed reply resolve it once' do
      offer = input(id: 'first', text: rehearsal[:human])
      item = prompt(offer: offer)
      expect(item).to include(kind: 'clarification', text: Legion::Gaia::VisibleGrowth::NEED_QUESTION)
      expect(deliver(offer: offer, id: 'first', visible_adjustment_ids: [])).to include(recorded: false)
      expect(context[:question]).to be_nil
      expect(deliver(offer: offer, id: 'first')).to include(durable: true)
      expect(context[:question]).to include(decision: 'hypothesis')
      expect(report[:concepts]).to be_empty
      expect(report[:pursuits]).to be_empty
      restart
      text = 'Sí, es una necesidad habitual.'
      answers[text] = 'confirmed'
      input(id: 'wrong-person', text: text, owner: 'other', in_reply_to: 'reply')
      input(id: 'wrong-thread', text: text, thread: 'other', in_reply_to: 'reply')
      input(id: 'wrong-project', text: text, project: 'other', in_reply_to: 'reply')
      input(id: 'conflict', text: text, in_reply_to: 'reply', response_exchange_id: 'wrong')
      input(id: 'aside', text: 'What time is rehearsal?')
      expect(requests.filter_map { |request| request[:clarification] }).to be_empty
      expect(report[:concepts]).to be_empty
      input(id: 'correct', text: text, in_reply_to: 'reply')
      expect(requests.filter_map { |request| request[:clarification] })
        .to contain_exactly(hash_including(decision: 'hypothesis'))
      expect(context[:question]).to be_nil
      expect(context[:clarification_interest]).to include(interested: true)
      expect(report[:concepts]).to be_empty
      expect(report[:hypotheses].size).to eq(1)
      expect(report[:pursuits]).to be_empty
      restart
      expect(context[:clarification_interest]).to include(interested: true)
      expect(report[:concepts]).to be_empty
      expect(report[:pursuits]).to be_empty
      expect(report[:observations]).to eq(6)
    end

    it 'does not ask when the owner opts out or the proposal is no longer current' do
      Legion::Settings.with_overlay(gaia: { learning: { show_milestones: false, ask_for_confirmation: false } }) do
        expect(prompt(offer: input(id: 'disabled', text: rehearsal[:human]))).to be_nil
      end
      offer = input(id: 'new', owner: 'other', text: rehearsal[:human])
      expect(prompt(offer: offer)).to include(kind: 'clarification')
      Legion::Settings.with_overlay(gaia: { learning: { ask_for_confirmation: false } }) do
        expect(deliver(offer: offer, id: 'new', owner: 'other')).to include(recorded: false)
      end
      expect(context(owner: 'other')[:question]).to be_nil
    end

    it 'will not turn a proposed or rejected answer into human confirmation' do
      offer = input(id: 'first', text: rehearsal[:human])
      expect(deliver(offer: offer, id: 'first')).to include(durable: true)
      text = 'Sí, es una necesidad habitual.'
      answers[text] = 'confirmed'
      answers[:review] = false
      input(id: 'rejected', text: text, in_reply_to: 'reply')
      expect(requests.last[:candidates]).to include(hash_including(group: 'clarification'))
      expect(context[:question]).to include(decision: 'hypothesis')
      expect(report[:concepts]).to be_empty
      expect(report[:pursuits]).to be_empty
    end

    it 'never uses a free-standing yes to confirm an unseen interpretation or start autonomous work' do
      offer = input(id: 'first', text: rehearsal[:human])
      expect(deliver(offer: offer, id: 'first')).to include(durable: true)
      answers['Yes.'] = 'confirmed'
      input(id: 'unrelated', text: 'Yes.')
      expect(requests.last).not_to have_key(:clarification)
      expect(context[:clarification_interest]).to be_nil
      expect(context[:question]).to include(decision: 'hypothesis')
      expect(report[:concepts]).to be_empty
      expect(report[:pursuits]).to be_empty
    end

    it 'withholds an ambiguous generic question when two interpretations share that wording' do
      first = rehearsal[:interpretation][:concepts].first
      second = first.merge(topic: 'atril', value: 'Preparar el atril de la orquesta para el ensayo.',
                           cues: %w[atril ensayo])
      rehearsal[:interpretation][:concepts] << second
      offer = input(id: 'two-topics', text: rehearsal[:human])
      expect(report[:hypotheses].size).to eq(2)
      expect(prompt(offer: offer)).to include(kind: 'onboarding')
      expect(context[:question]).to be_nil
    end

    it 'can repeat an unseen question for the exact admitted retry after restart without repeating the observation' do
      key = 'e' * 64
      offer = input(id: 'first', text: rehearsal[:human], event_key: key)
      expect(deliver(offer: offer, id: 'first', delivery_status: :interrupted)).to include(recorded: false)
      restart
      before = requests.size
      turn = { identity: person, conversation_id: 'thread', exchange_id: 'first', content: rehearsal[:human],
               event_key: key }
      repeated = described_class.observe_turn(**turn)
      expect(repeated).to include(observed: false, same_turn: true)
      expect(requests.size).to eq(before)
      caller = { requested_by: { type: :human, principal_id: person } }
      retry_offer = described_class.advise(caller: caller, conversation_id: 'thread', exchange_id: 'first',
                                           context_key: repeated.fetch(:context_key))
      expect(prompt(offer: retry_offer)).to include(kind: 'clarification')
      expect(deliver(offer: retry_offer, id: 'first')).to include(durable: true)
      restart
      expect(described_class.advise(caller: caller, conversation_id: 'thread', exchange_id: 'first',
                                    context_key: repeated[:context_key])).to be_empty
      expect(report[:observations]).to eq(1)
      expect(context[:clarifications]).to contain_exactly(hash_including(event: 'asked'))
    end

    %w[dismissed withdrawn declined].each do |outcome|
      it "suppresses a #{outcome} question after restart without inventing a preference" do
        offer = input(id: 'first', text: rehearsal[:human])
        expect(deliver(offer: offer, id: 'first')).to include(durable: true)
        text = { 'declined' => 'No, gracias.', 'dismissed' => 'Ahora no.', 'withdrawn' => 'Deja de preguntarme.' }
               .fetch(outcome)
        answers[text] = outcome
        input(id: 'response', text: text, in_reply_to: 'reply')
        expect(context[:question]).to be_nil
        expect(context[:clarifications]).to include(hash_including(event: outcome))
        if outcome == 'withdrawn'
          stop = context[:clarifications].find { |row| row[:event] == 'withdrawn' }
          expect(stop.keys).to contain_exactly(:event, :at)
        end
        restart
        expect(prompt(offer: input(id: 'repeat', text: rehearsal[:human]))).to be_nil
        expect(report[:preferences]).to be_empty
        expect(report[:concepts]).to be_empty
      end
    end
  end
end
