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
    allow(Legion::LLM).to receive(:structured) do |messages:, **|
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
      { valid: true, data: answer }
    end
    turns
  end

  it 'uses corroborated knowledge in the original language and removes a held fact before deletion' do
    turns = rehearsal
    submit(text: turns[:pattern][:human], thread: 'first', id: 'pattern')
    tentative = report[:hypotheses].first
    expect(advice(thread: 'first', id: 'pattern')[:system_prompt]).not_to include(tentative.fetch(:value))
    submit(text: turns[:echo][:human], thread: 'second', id: 'echo')
    fact = report[:concepts].first
    expect(fact[:evidence_ids].size).to eq(2)
    expect(advice(thread: 'second', id: 'echo')[:system_prompt]).to include(fact.fetch(:value), 'Inferred')
    expect(advice(thread: 'first', id: 'pattern')[:system_prompt]).not_to include(fact.fetch(:value))
    # This test has not prepared the second referent (the finished goal).
    # The human withdrawal here addresses the original opportunity alone.
    withdrawal = turns[:withdraw][:interpretation]
    withdrawal[:concepts].select! { |row| row[:kind] == 'opportunity' }
    withdrawal[:relevant_ids] = withdrawal[:concepts].map { |row| row.fetch(:ref) }
    submit(text: turns[:withdraw][:human], thread: 'withdraw', id: 'withdraw')
    expect(report[:concepts].first[:forget_pending]).to be(true)
    expect(advice(thread: 'second', id: 'later')[:system_prompt]).not_to include(fact[:value])
  end

  it 'rebuilds from retained facts after restart and immediately honors an owner correction without a model call' do
    turns = rehearsal
    submit(text: turns[:pattern][:human], thread: 'first')
    submit(text: turns[:echo][:human], thread: 'second')
    fact = report[:concepts].first
    restart
    expect(Legion::LLM).not_to receive(:structured)
    expect(advice(id: 'after-restart')[:system_prompt]).to include(fact.fetch(:value))
    replacement = 'Una lista para comparar partituras del ensayo.'
    receipt = Legion::Gaia.record_concept_feedback(identity: person, concept_id: fact[:id], outcome: 'corrected',
                                                   replacement: replacement, evidence_id: 'edit')
    expect(receipt[:recorded]).to be(true)
    updated = advice(id: 'updated')
    expect(updated[:system_prompt]).to include(replacement, 'Reported')
    expect(updated[:system_prompt]).not_to include(fact[:value])
    expect(advice(id: 'updated', user: 'unrelated')[:system_prompt]).to be_nil
  end

  it 'keeps an exception on its own turn and resumes the established style on the next request' do
    submit(text: 'I prefer detailed answers.', id: 'regular')
    baseline = advice(id: 'regular')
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

  it 'keeps one standing exposure and one active exception when only one directive fits' do
    rules = Legion::Extensions::Mesh::Helpers::PreferenceProfile::INSTRUCTION_MAP.fetch(:verbosity)
    policy = { show_milestones: false, context: { max_directives: 1 } }
    Legion::Settings.with_overlay(gaia: { learning: policy }) do
      inputs = ['I prefer detailed answers.', 'This time, keep it brief.', 'What next?', 'I prefer short answers.']
      projections = inputs.each_with_index.map do |text, index|
        exchange = "limited-#{index}"
        submit(text: text, id: exchange)
        offer = advice(id: exchange)
        expect(offer.fetch(:partner_directives).size).to eq(1)
        projection = Legion::LLM::Inference::EnrichmentInjector.gaia_projection(advisory: offer, **scope)
        ids = projection.fetch(:adjustment_ids)
        expect(ids.uniq).to eq(ids)
        expect(ids.size).to eq(index == 1 ? 2 : 1)
        applied = scope.merge(exchange_id: exchange, advisory_id: offer[:advisory_id], adjustment_ids: ids)
        receipt = acknowledge(reference: applied, response_id: "reply-#{index}")
        expect(receipt.dig(:receipt, :selected, :sources)).to contain_exactly(include(type: :preference))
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
      expect(corrected[:content]).to include(rules[:concise])
      expect(corrected[:content]).not_to include(rules[:detailed])
    end
  end

  [[0, 1], [0, 2], [1, 2]].each do |slots, limit|
    it "keeps the system stable with #{slots} slots, #{limit} directives and two standing preferences" do
      policy = { partner_model: { max_slots: slots }, learning: { context: { max_directives: limit } } }
      Legion::Settings.with_overlay(gaia: policy) do
        submit(text: 'I prefer detailed answers.', id: 'style')
        submit(text: 'I prefer markdown.', id: 'format')
        ordinary = advice(id: 'format')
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

  it 'keeps the selected facts stable until their evidence changes or the conversation changes' do
    pins = described_class.new
    key = { owner: 'owner', context_key: 'global', thread: 'thread', dialogue: 'current' }
    base = { kind: 'interest', topic: 'instrumentos', value: 'Violín', id: 'a', evidence_ids: ['one'],
             source: 'explicit' }
    another = base.merge(id: 'b', value: 'Trompeta')
    ids = ->(**params) { pins.select(**key, **params).map { |row| row[:source_id] } }
    expect(ids.call(facts: [base])).to eq(['a'])
    expect(ids.call(facts: [another, base])).to eq(['a'])
    expect(ids.call(thread: 'other', facts: [another, base])).to contain_exactly('a', 'b')
    expect(ids.call(facts: [another])).to eq(['b'])
    pins.clear!(owner: 'owner', context_key: 'global')
    expect(ids.call(facts: [another, base])).to contain_exactly('a', 'b')
  end
end
