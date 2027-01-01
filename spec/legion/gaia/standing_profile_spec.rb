# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind::StandingProfile do
  include_context 'a verified GAIA partnership'

  let(:advisory) { Legion::Gaia::Advisory }
  let(:scope) { { identity: person, conversation_id: 'c', context_key: 'global' } }

  before do
    Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
    allow(Legion::Gaia).to receive(:tick_result_for).and_return(nil)
  end

  def directions(offer:, lifetime:, **)
    ids = offer.fetch(:selected)[:adjustments].filter_map { |item| item[:adjustment_id] if item[:lifetime] == lifetime }
    Array(offer[:partner_directives]).filter_map { |row| row[:text] if ids.include?(row[:id]) }
  end

  def turn_reference(offer:, exchange_id:, **)
    rows = offer.fetch(:selected)[:adjustments].select do |item|
      item[:lifetime] == :turn && item[:source] == :mind && !Legion::Gaia::VisibleGrowth::PROMPTS.key?(item[:kind])
    end
    scope.merge(advisory_id: offer.fetch(:advisory_id), exchange_id: exchange_id, adjustment_ids: rows.map do |item|
      item[:adjustment_id]
    end)
  end

  def acknowledge(reference:, **fields)
    applied = reference.except(:identity, :advisory_id).merge(response_id: 'acknowledged',
                                                              delivery_status: :returned, **fields)
    Legion::Gaia.record_response_applied(**reference.slice(:identity, :advisory_id), applied: applied)
  end

  def rehearsal
    turns = Legion::JSON.load(File.read(File.expand_path('../../../examples/conversations/rehearsal.json',
                                                         __dir__))).fetch(:turns)
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      input = Legion::JSON.load(messages.first.fetch(:content))
      row = turns.values.find { |entry| entry[:human] == input[:human] }
      answer = if input[:candidates]
                 checks = input[:candidates].map do |candidate|
                   proof = row.fetch(:checks).find do |item|
                     item.slice(:group, :proposal) == candidate.slice(:group, :proposal)
                   end
                   { ref: candidate[:ref], supported: proof && proof[:supported] }
                 end
                 { checks: checks }
               else
                 row.fetch(:interpretation)
               end
      narration(text: Legion::JSON.dump(answer))
    end
    turns
  end

  describe '#direction' do
    subject(:profile) { described_class.new }

    let(:check) do
      'Does the child’s own completion record name the destination task and the same parent and relationship ' \
        'identifiers as the original handoff, and is there independent evidence from the destination runner ' \
        'that its result was stored for this exact attempt before the scheduler selected the expected next ' \
        'step in the workflow?'
    end
    let(:other) { 'Could another attempt account for that result?' }
    let(:sources) { { fact_ids: ['prior'], goal_ids: [] } }
    let(:turn) { { direction: { ref: 'prior', check:, countercheck: nil } } }

    it 'fits a complete UTF-8 check in transient guidance even under a smaller stored concept limit' do
      expect(check.length).to eq(320)
      expect(check.bytesize).to eq(322)
      limits = { max_value_bytes: 16, max_evidence_bytes: check.bytesize }
      Legion::Settings.with_overlay(extensions: { agentic: { language: { partner: limits } } }) do
        expect(profile.direction(turn:, sources:)).to include(text: check, lifetime: :turn,
                                                              replayable: false, temporary: true)
      end
    end

    it 'carries a reviewed check once on the answering turn without creating partner evidence' do
      human = 'How can I verify a child task completed independently after a parent handoff?'
      calls = []
      allow(Legion::LLM).to receive(:started?).and_return(true)
      allow(Legion::LLM).to receive(:chat) do |messages:, **|
        input = Legion::JSON.load(messages.last[:content])
        calls << input
        if input[:candidates]
          expect(input[:candidates]).to include(include(group: 'direction', proposal: include(check:)))
          votes = input[:candidates].map { |row| { ref: row[:ref], supported: true } }
          next narration(text: Legion::JSON.dump(checks: votes))
        end

        question = { kind: 'question', domain: 'general', focus: 'verification', scope: 'turn', alternative: '',
                     evidence: human }
        proposal = { domain: 'general', topic: '', cues: [], relevant_ids: [], preferences: [], concepts: [],
                     signals: [question], direction: { check:, countercheck: '', ref: '', evidence: human } }
        narration(text: Legion::JSON.dump(proposal))
      end
      submit(text: human, id: 'parent')
      offer = advice(id: 'parent')
      expect(calls.size).to eq(2)
      expect(directions(offer:, lifetime: :turn)).to eq([check])
      projected = Legion::LLM::Inference::EnrichmentInjector.gaia_projection(
        advisory: offer, identity: person, conversation_id: 'c', context_key: 'global'
      )
      expect(projected.fetch(:turn_block).text.scan(check).size).to eq(1)
      expect(projected[:content].to_s).not_to include(check)
      expect(projected[:replay_block]&.text.to_s).not_to include(check)
      issued = scope.merge(exchange_id: 'parent', advisory_id: offer.fetch(:advisory_id))
      expect(Legion::Gaia.advisory_current?(**issued)).to be(true)
      limits = { max_evidence_bytes: check.bytesize - 1 }
      Legion::Settings.with_overlay(extensions: { agentic: { language: { partner: limits } } }) do
        expect(Legion::Gaia.advisory_current?(**issued)).to be(false)
      end
      expect(calls.size).to eq(2)
      expect(report).to include(observations: 1, concepts: [], preferences: {}, pursuits: [])
    end

    it 'counts the joining newline and never sends a partial check when the live byte budget shrinks' do
      turn[:direction][:countercheck] = other
      text = "#{check}\n#{other}"
      limits = { max_evidence_bytes: text.bytesize }
      Legion::Settings.with_overlay(extensions: { agentic: { language: { partner: limits } } }) do
        expect(profile.direction(turn:, sources:)[:text]).to eq(text)
      end
      limits[:max_evidence_bytes] -= 1
      Legion::Settings.with_overlay(extensions: { agentic: { language: { partner: limits } } }) do
        expect(profile.direction(turn:, sources:)).to be_nil
      end
    end

    it 'requires live source eligibility and applies a tighter Defense boundary to every part' do
      expect(profile.direction(turn:, sources: { fact_ids: [], goal_ids: [] })).to be_nil
      expect(profile.direction(turn: turn.merge(withdrawal: true), sources:)).to be_nil
      turn[:direction] = { check: other, countercheck: check, ref: 'prior' }
      policy = { defense: { conversation_boundary: { label_bytes: other.bytesize } } }
      Legion::Settings.with_overlay(extensions: { agentic: policy }) do
        expect(profile.direction(turn:, sources:)).to be_nil
      end
    end
  end

  it 'omits a complete requested check from the offer and credits only the delivered profile' do
    submit(text: 'For code reviews, I prefer tests.')
    step = Legion::Gaia::Mind::Preparation::STEPS.fetch('tests')
    submit(text: "Review this patch. #{step}", id: 'exact')
    offer = advice(id: 'exact')
    expect(directions(offer:, lifetime: :turn)).to be_empty
    expect(offer.dig(:selected, :adjustments)).not_to include(include(field: 'partner_priority'))
    projection = Legion::LLM::Inference::EnrichmentInjector.gaia_projection(advisory: offer, **scope)
    expect(projection).not_to have_key(:turn_block)
    reference = scope.merge(advisory_id: offer.fetch(:advisory_id), exchange_id: 'exact',
                            adjustment_ids: projection.fetch(:adjustment_ids))
    expect(acknowledge(reference:)).to include(recorded: true, durable: true)
    expect(acknowledge(reference:)).to include(recorded: false, reason: :duplicate_receipt)

    submit(text: "Review this patch. #{step.sub('after', 'before')}", id: 'changed')
    changed = advice(id: 'changed')
    expect(changed.fetch(:system_prompt)).to eq(offer.fetch(:system_prompt))
    expect(directions(offer: changed, lifetime: :turn)).to contain_exactly(a_string_including(step))
  end

  it 'adds an established interest from the next turn without restating it or crossing bonds' do
    statement = 'Me interesan los grabados botánicos.'
    value = 'Grabados con motivos botánicos'
    query = '¿Cuál es una buena muestra de grabados?'
    item = { kind: 'interest', topic: 'grabados', value: value, action: 'assert', scope: 'standing',
             ref: '', cues: ['grabados'], source: 'explicit', confidence: 0.95, evidence: statement,
             evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
             review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      input = Legion::JSON.load(messages.last.fetch(:content))
      data = if input[:candidates]
               { checks: input[:candidates].map { |row| { ref: row[:ref], supported: row[:evidence] == statement } } }
             else
               { domain: 'general', topic: 'grabados', cues: ['grabados'], preferences: [], signals: [],
                 relevant_ids: input[:human] == query ? input[:prior].map { |row| row[:ref] } : [],
                 concepts: input[:human] == statement ? [item] : [],
                 direction: { check: '', countercheck: '', evidence: '', ref: '' } }
             end
      narration(text: Legion::JSON.dump(data))
    end
    submit(text: statement, id: 'opening')
    concept = report[:concepts].fetch(0)
    expect(advice(id: 'opening')[:system_prompt]).not_to include(value)
    submit(text: query, id: 'next')
    next_turn = advice(id: 'next')
    baseline = next_turn.fetch(:system_prompt)
    expect(baseline.scan(value).length).to eq(1)
    expect(Array(next_turn[:partner_context_items])).not_to include(include(kind: 'fact'))
    submit(text: query, thread: 'new', project: 'orchard', id: 'other')
    expect(advice(id: 'other', thread: 'new')[:system_prompt]).to eq(baseline)
    expect(advice(id: 'other', thread: 'new', user: 'foreign')[:system_prompt]).to be_nil
    restart
    submit(text: statement, id: 'again')
    expect(advice(id: 'again')[:system_prompt]).to eq(baseline)
    removed = Legion::Gaia.record_concept_feedback(identity: person, concept_id: concept[:id],
                                                   outcome: 'forgotten', confirm: true, evidence_id: 'remove')
    expect(removed).to include(recorded: true)
    expect(advice(id: 'again')[:system_prompt]).not_to include(value)
    restart
    expect(advice(id: 'new')[:system_prompt]).not_to include(value)
  end

  it 'keeps the current restatement out of both layers and recalls it on a later related request' do
    turns = rehearsal
    submit(text: turns[:pattern][:human], thread: 'first', id: 'pattern')
    tentative = report[:hypotheses].first
    expect(advice(thread: 'first', id: 'pattern')[:system_prompt]).not_to include(tentative.fetch(:value))
    submit(text: turns[:echo][:human], thread: 'second', id: 'echo')
    fact = report[:concepts].first
    expect(fact[:evidence_ids].size).to eq(2)
    present = advice(thread: 'second', id: 'echo')
    expect(present[:system_prompt]).not_to include(fact.fetch(:value))
    expect(Array(present[:partner_context_items])).not_to include(include(kind: 'fact'))
    expect(advice(thread: 'first', id: 'pattern')[:system_prompt]).not_to include(fact.fetch(:value))
    submit(text: turns[:leaving][:human], thread: 'third', id: 'leaving')
    later = advice(thread: 'third', id: 'leaving')
    expect(later[:system_prompt]).to eq(present[:system_prompt])
    expect(later[:partner_context_items]).to include(include(kind: 'fact', text: include(fact[:value], 'Inferred')))
    # This test has not prepared the second referent (the finished goal).
    # The human withdrawal here addresses the original opportunity alone.
    withdrawal = turns[:withdraw][:interpretation]
    withdrawal[:concepts].select! { |row| row[:kind] == 'opportunity' }
    withdrawal[:relevant_ids] = withdrawal[:concepts].map { |row| row.fetch(:ref) }
    submit(text: turns[:withdraw][:human], thread: 'withdraw', id: 'withdraw')
    expect(report[:concepts].first[:forget_pending]).to be(true)
    expect(advice(thread: 'second', id: 'later')[:system_prompt]).not_to include(fact[:value])
    expect(Array(advice(thread: 'third', id: 'leaving')[:partner_context_items])).not_to include(include(kind: 'fact'))
  end

  it 'keeps corrected opportunities in the record without promoting them to standing instructions' do
    turns = rehearsal
    submit(text: turns[:pattern][:human], thread: 'first')
    submit(text: turns[:echo][:human], thread: 'second')
    fact = report[:concepts].first
    restart
    expect(Legion::LLM).not_to receive(:structured)
    expect(advice(id: 'after-restart')[:system_prompt]).not_to include(fact.fetch(:value))
    replacement = 'Una lista para comparar partituras del ensayo.'
    receipt = Legion::Gaia.record_concept_feedback(identity: person, concept_id: fact[:id], outcome: 'corrected',
                                                   replacement: replacement, evidence_id: 'edit')
    expect(receipt[:recorded]).to be(true)
    updated = advice(id: 'updated')
    expect(report[:concepts].first).to include(value: replacement, source: 'explicit')
    expect(updated[:system_prompt]).not_to include(fact[:value], replacement)
    expect(advice(id: 'updated', user: 'unrelated')[:system_prompt]).to be_nil
  end

  it 'keeps an exception on its own turn and resumes the established style on the next request' do
    submit(text: 'I prefer detailed answers.', id: 'regular')
    first = advice(id: 'regular')
    expect(first[:system_prompt]).not_to include('detailed')
    expect(directions(offer: first, lifetime: :turn).join).to include('detailed')
    submit(text: 'Can we ship?', id: 'after')
    baseline = advice(id: 'after')
    expect(directions(offer: baseline, lifetime: :profile).join).to include('detailed')
    submit(text: 'This time, keep it brief.', id: 'exception')
    exception = advice(id: 'exception')
    expect(exception[:system_prompt]).to eq(baseline[:system_prompt])
    expect(directions(offer: exception, lifetime: :profile)).to eq(directions(offer: baseline, lifetime: :profile))
    expect(directions(offer: exception, lifetime: :turn).join).to include('brief')
    expect(directions(offer: exception, lifetime: :profile).join).not_to include('brief')
    submit(text: 'Can we ship?', id: 'next')
    expect(directions(offer: advice(id: 'next'), lifetime: :profile).join).to include('detailed')
  end

  it 'keeps an operation-specific preference out of the standing profile' do
    submit(text: 'I prefer short answers.', id: 'regular')
    submit(text: 'For code reviews, I prefer detailed answers.', id: 'rule')
    submit(text: 'Review this patch.', id: 'patch')
    patch = advice(id: 'patch')
    expect(directions(offer: patch, lifetime: :turn).join).to include('detailed')
    expect(patch[:system_prompt]).not_to include('detailed')
  end

  it 'keeps the same profile bytes when existing preferences are restated in another order' do
    short = 'I prefer short answers.'
    format = 'I prefer markdown.'
    submit(text: short, id: 'style')
    submit(text: format, id: 'format')
    messages = ['Continue.', short, 'Please continue.', format, 'Can we proceed?']
    profiles = messages.each_with_index.map do |text, index|
      id = "repeat-#{index}"
      submit(text:, thread: id, id:)
      advice(thread: id, id:).fetch(:system_prompt)
    end
    expect(profiles.first).to include('brief', 'markdown')
    expect(profiles.uniq).to eq([profiles.first])
  end

  it 'keeps the earlier turn eligible across restatements but never revives it after a real change' do
    style = 'I prefer detailed answers.'
    format = 'I prefer markdown.'
    submit(text: style, id: 'style')
    submit(text: format, id: 'format')
    submit(text: 'This time, keep it brief.', id: 'override')
    original = advice(id: 'override')
    reference = turn_reference(offer: original, exchange_id: 'override')
    expect(acknowledge(reference:)).to include(recorded: true, durable: true)
    expect(advisory.turn_context_current?(**reference)).to be(true)

    [style, format, style].each_with_index do |text, index|
      id = "restatement-#{index}"
      submit(text:, id:)
      current = advice(id:)
      expect(current.fetch(:system_prompt)).to eq(original.fetch(:system_prompt))
      expect(advisory.turn_context_current?(**reference, current_advisory_id: current[:advisory_id])).to be(true)
      expect(advisory.turn_context_current?(**reference)).to be(true)
    end

    submit(text: 'I prefer short answers.', id: 'correction')
    expect(advisory.turn_context_current?(**reference)).to be(false)
    submit(text: style, id: 'restore')
    expect(advisory.turn_context_current?(**reference)).to be(false)
  end

  it 'keeps one standing exposure and one active exception when only one directive fits' do
    rules = Legion::Extensions::Mesh::Helpers::PreferenceProfile::INSTRUCTION_MAP.fetch(:verbosity)
    policy = { show_milestones: false, context: { max_directives: 1 } }
    Legion::Settings.with_overlay(gaia: { learning: policy }) do
      submit(text: 'I prefer detailed answers.', id: 'initial')
      inputs = ['What did we miss?', 'This time, keep it brief.', 'What next?', 'I prefer short answers.']
      projections = inputs.each_with_index.map do |text, index|
        exchange = "limited-#{index}"
        submit(text: text, id: exchange)
        offer = advice(id: exchange)
        expect(offer.fetch(:partner_directives).size).to eq(1)
        projection = Legion::LLM::Inference::EnrichmentInjector.gaia_projection(advisory: offer, **scope)
        ids = projection.fetch(:adjustment_ids)
        expect(ids.uniq).to eq(ids)
        expect(ids.size).to eq([1, 3].include?(index) ? 2 : 1)
        applied = scope.merge(exchange_id: exchange, advisory_id: offer[:advisory_id], adjustment_ids: ids)
        receipt = acknowledge(reference: applied, response_id: "reply-#{index}")
        sources = receipt.dig(:receipt, :selected, :sources)
        if index == 3
          expect(sources).to be_empty
        else
          expect(sources).to contain_exactly(include(type: :preference))
        end
        projection
      end
      baseline, exception, ordinary, corrected = projections
      expect(baseline[:content].scan(rules[:detailed]).size).to eq(1)
      expect(ordinary[:content]).to eq(baseline[:content])
      if exception[:turn_block]
        expect(exception[:content]).to eq(baseline[:content])
        expect(exception[:turn_block].text).to include(rules[:concise])
      else
        expect(exception[:content]).to start_with(baseline[:content]).and include(rules[:concise])
      end
      expect(corrected[:turn_block].text).to include(rules[:concise])
      expect(corrected[:content]).not_to include(rules[:detailed], rules[:concise])
      submit(text: 'Please continue.', id: 'fresh', thread: 'new-thread')
      expect(advice(thread: 'new-thread', id: 'fresh')[:system_prompt]).to include(rules[:concise])
    end
  end

  [[0, 1], [0, 2], [1, 2]].each do |slots, limit|
    it "keeps the system stable with #{slots} slots, #{limit} directives and two standing preferences" do
      policy = { partner_model: { max_slots: slots }, learning: { context: { max_directives: limit } } }
      Legion::Settings.with_overlay(gaia: policy) do
        submit(text: 'I prefer detailed answers.', id: 'style')
        submit(text: 'I prefer markdown.', id: 'format')
        submit(text: 'Can we proceed?', id: 'ordinary')
        ordinary = advice(id: 'ordinary')
        submit(text: 'This time, keep it brief.', id: 'override')
        exception = advice(id: 'override')
        expect(exception[:system_prompt]).to eq(ordinary[:system_prompt])
        expect(directions(offer: exception, lifetime: :turn).join).to include('brief')
        [ordinary, exception].each do |offer|
          expect(offer[:partner_directives].size).to be <= limit
          expect(offer.dig(:selected, :sources).size).to be <= slots
        end
        overflow = ordinary.dig(:selected, :adjustments).select do |item|
          item[:field] == 'working_preference' && item[:lifetime] == :turn
        end
        expect(overflow).not_to be_empty
        expect(overflow).to all(include(replayable: false))
        injector = Legion::LLM::Inference::EnrichmentInjector
        current = injector.gaia_projection(advisory: exception, **scope)
        next unless current[:turn_block]

        expect(current[:content]).to eq(injector.gaia_projection(advisory: ordinary, **scope)[:content])
      end
    end
  end

  it 'does not let a strong one-turn memory displace a standing habit at the slot limit' do
    Legion::Gaia::BehavioralSynapse.crystallize(identity: person, domain: 'tone', directive: 'Use a calm tone',
                                                evidence_trace_ids: %w[first second], origin: 'emergent')
    trace = { trace_id: 'current', domain_tags: ["partner:#{person}", 'package'], strength: 0.97,
              emotional_intensity: 1.0, content_payload: 'Check package exports.' }
    allow(Legion::Gaia).to receive(:tick_result_for).with(**scope, exchange_id: 'now').and_return(
      exchange_id: 'now', results: { memory_retrieval: { traces: [trace] } }
    )
    Legion::Settings.with_overlay(gaia: { partner_model: { max_slots: 1 } }) do
      baseline = advice(id: 'before').fetch(:system_prompt)
      expect(baseline).to include('Use a calm tone')
      current = advice(id: 'now')
      expect(current[:system_prompt]).to eq(baseline)
      expect(current.fetch(:partner_context_items)).to contain_exactly(include(text: trace[:content_payload]))
      legacy = Legion::Gaia::PartnerModel.build(identity: person, traces: [trace])
      expect(legacy).to contain_exactly(include(source_id: trace[:trace_id]))
    end
  end

  it 'credits a recalled trace only with its rendered turn item and never authorizes it for replay' do
    submit(text: 'Can we ship this release?', id: 'release')
    trace = { trace_id: 'package-check', domain_tags: ["partner:#{person}", 'package'], strength: 0.9,
              content_payload: 'Check the package manifest.' }
    selection = scope.merge(exchange_id: 'release')
    allow(Legion::Gaia).to receive(:tick_result_for).with(**selection).and_return(
      exchange_id: 'release', results: { memory_retrieval: { traces: [trace, trace.dup] } }
    )
    offer = advice(id: 'release')
    expect(offer[:system_prompt]).not_to include(trace[:content_payload])
    item = offer.fetch(:partner_context_items).find { |row| row[:kind] == 'trace' }
    expect(item.fetch(:text)).to eq(trace[:content_payload])
    selected = offer.fetch(:selected)
    expect(selected[:trace_ids]).to eq([trace[:trace_id]])
    link = { type: :trace, field: :context, source_id: trace[:trace_id], adjustment_id: item[:id] }
    expect(selected[:sources]).to include(hash_including(link))
    expect(selected[:adjustments]).to include(hash_including(adjustment_id: item[:id], replayable: false))
    reference = selection.merge(advisory_id: offer[:advisory_id], adjustment_ids: [item[:id]])
    system = selected[:adjustments].find { |row| row[:field] == :system_prompt }
    invalid = acknowledge(reference: reference, adjustment_ids: [system[:adjustment_id]], trace_ids: [trace[:trace_id]])
    expect(invalid).to include(recorded: false, reason: :unselected_ids)
    receipt = acknowledge(reference: reference, trace_ids: [trace[:trace_id]])
    expect(receipt).to include(recorded: true, durable: true)
    expect(receipt.dig(:receipt, :trace_ids)).to eq([trace[:trace_id]])
    expect(advisory.turn_context_current?(**reference)).to be(false)
  end

  it 'admits only delivered turn guidance in the original dialogue and revokes it after a lasting edit' do
    submit(text: 'I prefer detailed answers.', id: 'regular')
    submit(text: 'This time, keep it brief.', id: 'exception')
    reference = turn_reference(offer: advice(id: 'exception'), exchange_id: 'exception')
    expect(reference[:adjustment_ids]).not_to be_empty
    expect(advisory.turn_context_current?(**reference)).to be(false)
    expect(acknowledge(reference: reference)).to include(recorded: true, durable: true)
    expect(advisory.turn_context_current?(**reference)).to be(true)
    %i[identity context_key conversation_id exchange_id advisory_id].each do |key|
      expect(advisory.turn_context_current?(**reference, key => 'other')).to be(false)
    end
    expect(advisory.turn_context_current?(**reference, adjustment_ids: ['unselected'])).to be(false)
    expect(advisory.turn_context_current?(**reference, adjustment_ids: [])).to be(false)
    submit(text: 'Can we ship?', id: 'next')
    current = advice(id: 'next')
    expect(Legion::Gaia.mind).not_to receive(:replay_context)
    expect(advisory.turn_context_current?(**reference, current_advisory_id: current[:advisory_id])).to be(true)
    submit(text: 'I prefer short answers.', id: 'corrected')
    expect(advisory.turn_context_current?(**reference, current_advisory_id: current[:advisory_id])).to be(false)
    revised = advice(id: 'corrected')
    expect(advisory.turn_context_current?(**reference, current_advisory_id: revised[:advisory_id])).to be(false)
    expect(Legion::Gaia::ResponseAttribution.status_for(identity: person)).to include(pending: 1)
  end

  it 'checks repeated identical prompts against one fresh owner projection and preserves separate exchange IDs' do
    submit(text: 'I prefer detailed answers.', id: 'regular')
    expected = %w[first second].to_h do |exchange|
      submit(text: 'This time, keep it brief.', id: exchange)
      reference = turn_reference(offer: advice(id: exchange), exchange_id: exchange)
      receipt = acknowledge(reference: reference, response_id: "reply-#{exchange}")
      expect(receipt[:durable]).to be(true)
      [reference[:advisory_id], reference.slice(:exchange_id, :adjustment_ids)]
    end
    expect(Legion::Gaia.mind).to receive(:replay_context).once.and_call_original
    approvals = advisory.turn_contexts(**scope)
    expect(approvals).to eq(expected)
    approvals.values.first[:adjustment_ids].clear
    submit(text: 'What next?', id: 'current')
    submission = scope.merge(current_advisory_id: advice(id: 'current').fetch(:advisory_id))
    expect(advisory.turn_contexts(**submission)).to eq(expected)
    expect(advisory.turn_contexts(**submission, conversation_id: 'another')).to eq({})
    expect(advisory.turn_contexts(**submission, context_key: 'another')).to eq({})
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
      expect(advisory.turn_contexts(**submission)).to eq({})
    end
    submit(text: 'I prefer short answers.', id: 'changed')
    expect(advisory.turn_contexts(**submission)).to eq({})
  end

  it 'orders only standing interests and preferences independently of activity, task and project' do
    profile = described_class.new
    base = { kind: 'interest', scope: 'standing', topic: 'instrumentos', value: 'Violín',
             id: 'a', evidence_ids: ['one'], source: 'explicit' }
    another = base.merge(id: 'b', value: 'Trompeta')
    excluded = [base.merge(id: 'c', scope: 'project'), base.merge(id: 'd', kind: 'need'),
                base.merge(id: 'e', kind: 'opportunity'), base.merge(id: 'f', scope: 'turn')]
    active = [another, base, *excluded]
    expect(profile.select(facts: active).map { |row| row[:source_id] }).to eq(%w[a b])
    expect(profile.select(facts: active.reverse)).to eq(described_class.new.select(facts: active))
    expect(profile.select(facts: [another])).to contain_exactly(include(source_id: 'b'))
  end
end
