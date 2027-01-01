# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind::Withdrawal do
  include_context 'a verified GAIA partnership'

  let(:short) { 'I prefer concise verbosity for my answers.' }
  let(:format) { 'I prefer a structured format in my answers.' }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      request = Legion::JSON.load(messages.first.fetch(:content))
      data = if request[:candidates]
               { checks: request[:candidates].map { |row| { ref: row[:ref], supported: true } } }
             else
               interpret(request)
             end
      narration(text: Legion::JSON.dump(data))
    end
  end

  def deliver(text, **scope)
    Legion::Gaia.observe_turn(identity: person, conversation_id: 'c', exchange_id: SecureRandom.uuid,
                              content: text, **scope)
  end

  def feedback(id, outcome: 'forgotten')
    Legion::Gaia.record_concept_feedback(identity: person, concept_id: id, confirm: true, outcome: outcome,
                                         evidence_id: SecureRandom.uuid)
  end

  def interpret(request)
    text = request.fetch(:human)
    base = { domain: 'general', topic: '', cues: [], relevant_ids: [], preferences: [], signals: [], concepts: [],
             direction: { check: '', countercheck: '', evidence: '', ref: '' } }
    return base unless [short, format].include?(text) || text.start_with?('Please forget')

    domain, value = text.include?('verbosity') ? %w[verbosity concise] : %w[format structured]
    fact = { kind: 'preference', source: 'explicit', scope: 'standing', evidence: text, confidence: 1.0,
             evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
             review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
    if text.start_with?('Please forget')
      ref = request[:prior].find { |item| item[:topic] == domain }
      fact.merge!(action: 'forget', topic: '', value: '', cues: [], ref: ref.fetch(:ref))
    else
      fact.merge!(action: 'assert', topic: domain, value: value, cues: [domain], ref: '')
      base[:preferences] << { domain: domain, value: value, evidence: text, task: '', operation: 'set',
                              scope: 'standing' }
    end
    base.merge(concepts: [fact])
  end

  it 'withdraws the current revision after same-thread repetition and evidence compaction' do
    limits = { partner_knowledge: { max_episodes: 1 } }
    Legion::Settings.with_overlay(extensions: { agentic: { memory: limits } }) do
      2.times { expect(deliver(short)).to include(observed: true, interpreted: true) }
      deliver(format)
    end
    concept = report[:concepts].find { |item| item[:topic] == 'verbosity' }
    expect(concept[:evidence_ids].size).to eq(1)
    row = store.read(identity: person).fetch(:contexts).first[:preferences].find { |item| item[:domain] == 'verbosity' }
    expect(row[:fact_id]).to eq(concept[:id])
    expect(concept[:evidence_ids]).not_to include(row[:id])
    expect(feedback(concept[:id])).to include(recorded: true)
    restart
    expect(report[:preferences]).to eq('format' => 'structured')
    submit(text: 'Describe the release.', id: 'later', project: 'new')
    expect(directives(id: 'later').join).not_to include('brief')
  end

  it 'keeps a newer, independently supplied typed replacement when an older claim goes away' do
    deliver(short)
    concept = report[:concepts].first
    deliver('I prefer detailed answers.')
    expect(report[:preferences]).to include('verbosity' => 'detailed')
    expect(feedback(concept[:id])).to include(recorded: true)
    restart
    expect(report[:preferences]).to include('verbosity' => 'detailed')
  end

  it 'withholds global preferences in every project and reports a full queue without claiming acceptance' do
    2.times { deliver(short) }
    deliver(format)
    expect(report(project: 'a')[:preferences]).to include('verbosity' => 'concise', 'format' => 'structured')
    facts = report[:concepts].to_h { |item| [item[:topic], item[:id]] }
    Legion::Settings.with_overlay(gaia: { learning: { context: { pending_removals: 1 } } }) do
      expect(deliver('Please forget my concise verbosity preference.')).to include(withdrawal: :pending)
      expect(report(project: 'a')[:preferences]).to eq('format' => 'structured')
      expect(deliver('Please forget my structured format preference.')).to include(withdrawal: :hold_capacity)
    end
    restart
    expect(report[:preferences]).to be_empty
    expect(report(project: 'b')[:preferences]).to be_empty
    suspended = report[:concepts].find { |row| row[:topic] == 'format' }
    expect(suspended).to include(hold_capacity: true, paused: true)
    expect(suspended).not_to have_key(:forget_pending)
    expect(feedback(facts.fetch('verbosity'), outcome: 'kept')).to include(recorded: true)
    expect(report(project: 'a')[:preferences]).to eq('verbosity' => 'concise')
    expect(feedback(facts.fetch('format'))).to include(recorded: true)
    expect(report[:concepts].size).to eq(1)
  end
end
