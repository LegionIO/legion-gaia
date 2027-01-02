# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'

RSpec.describe Legion::Gaia, 'reviewed human prose' do
  include_context 'a verified GAIA partnership'
  include_context 'a deferred GAIA interpretation'

  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:claim) { 'A migration checklist before the release' }
  let(:question) { 'What about rollback?' }
  let(:calls) { [] }
  let(:jobs) { [] }
  let(:pending) { false }
  let(:topic) { 'migration checklist' }
  let(:body) { "Before the release I need a migration checklist.\n\nThe review should cover each migration step." }

  before do
    runner = Legion::Extensions::Agentic::Learning::TurnJobs
    install_worker_principal
    allow(runner).to receive_messages(hosted?: pending, available?: true)
    allow(runner).to receive(:submit) do |operation:, **|
      jobs << operation
      { success: true, status: :queued }
    end
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      input = Legion::JSON.load(messages.last.fetch(:content))
      calls << input
      narration(text: Legion::JSON.dump(interpretation(input: input)))
    end
  end

  def interpretation(input:, **)
    human = input.fetch(:human)
    if input[:candidates]
      return { checks: input[:candidates].map { |row| { ref: row[:ref], supported: row[:evidence] == human } } }
    end

    turn = { domain: task, topic: topic, cues: %w[release migration], relevant_ids: [],
             preferences: [], signals: [], concepts: [],
             direction: { check: '', countercheck: '', evidence: '', ref: '' } }
    if human == question
      turn[:signals] << { kind: 'question', focus: 'rollback', domain: task, alternative: '',
                          scope: 'turn', evidence: human }
    elsif claim
      turn[:concepts] << { kind: 'need', topic: topic, value: claim, action: 'assert', scope: 'standing',
                           ref: '', cues: turn[:cues], source: 'explicit', confidence: 0.93, evidence: human,
                           evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
                           review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
    end
    turn
  end

  def submit_prose(text: body, id: 'opening', **, &)
    described_class.observe_turn(identity: person, content: text, conversation_id: 'c', exchange_id: id,
                                 event_key: Digest::SHA256.hexdigest(id), **, &)
  end

  def context_state
    store.read(identity: person).fetch(:contexts).first
  end

  [false, true].each do |deferred|
    context(deferred ? 'after the learning worker commits' : 'during the original request') do
      let(:pending) { deferred }

      ["\n\n", "\r\n\r\n", ': '].each do |separator|
        it "retains one checked topic and one follow-up with #{separator.inspect}" do
          text = body.sub("\n\n", separator)
          receipt = submit_prose(text: text)
          expect(receipt).to include(observed: true, learned: !pending)
          if pending
            expect(receipt).to include(interpretation_status: :queued, evidence_changes: [])
            expect(context_state[:threads]).to be_empty
            job = jobs.shift
            expect(job.call).to include(success: true, status: :learned)
            expect(job.call).to include(success: false, status: :stale)
          end
          expect(submit_prose(text: text)).to include(reason: :duplicate, learned: false)
          expect(context_state[:threads]).to contain_exactly(include(task: task))
          expect(context_state[:domain_counts]).to eq(release_review: 1)
          opening = advice(id: 'opening')
          expect(Array(opening[:partner_context_items])).not_to include(include(kind: 'fact'))
          expect(opening[:system_prompt].to_s).not_to include(claim)
          expect(report[:concepts]).to include(include(kind: 'need', value: claim))
          tick = described_class.heartbeat
          expect(tick.dig(:results, :sensory_processing, :filtered, 0, :domain)).to eq(task)
          expect(described_class.sensory_buffer).to be_empty
          pair = [{ role: :user, content: text }, { role: :assistant, content: 'The checklist is ready.' }]
          submit_prose(text: question, id: 'follow') { |**| pair }
          jobs.shift&.call
          recent = pair.map { |row| row.merge(role: row[:role].to_s) }
          expect(calls.last(2)).to all(include(human: question, recent_turns: recent))
          expect(context_state[:threads]).to be_empty
          expect(context_state[:episodes]).to contain_exactly(include(task: task, follow_up: 'rollback'))
          expect(report[:observations]).to eq(2)
        end
      end

      [nil, 'Unrelated bicycle repair'].each do |value|
        context(value ? 'when the assertion lacks support' : 'when only the domain was guessed') do
          let(:claim) { value }

          it 'keeps the contact without opening an empty task or forecasting another turn' do
            expect(submit_prose).to include(observed: true, learned: false, task: 'general', evidence_changes: [])
            expect(jobs.shift.call).to include(status: :interpreted) if pending
            expect(context_state[:threads]).to be_empty
            expect(context_state[:domain_counts]).to be_nil
            expect(report).to include(concepts: [], hypotheses: [], anticipations: [])
            tick = described_class.heartbeat
            expect(tick.dig(:results, :sensory_processing, :filtered, 0, :domain)).to eq('general')
          end
        end
      end
    end
  end

  context 'with deferred interpretation' do
    let(:pending) { true }

    it 'retains a late review for later turns without replaying a drained signal' do
      expect(submit_prose).to include(interpretation_status: :queued)
      tick = described_class.heartbeat
      expect(tick.dig(:results, :sensory_processing, :filtered, 0, :domain)).to eq('general')
      expect(jobs.shift.call).to include(success: true, status: :learned)
      expect(described_class.sensory_buffer).to be_empty
      expect(context_state[:domain_counts]).to eq(release_review: 1)
      expect(report[:observations]).to eq(1)
    end

    it 'respects a veto committed after the review but before the turn is published' do
      expect(submit_prose).to include(interpretation_status: :queued)
      mind = described_class.mind
      allow(mind).to receive(:cache_reviewed_prose).and_wrap_original do |publish, **options|
        veto = mind.observe(identity: person, conversation_id: 'c', exchange_id: 'veto',
                            content: 'Stop checking rollback for releases.')
        expect(veto).to include(recorded: true, evidence_changes: include(:vetoes))
        publish.call(**options)
      end
      expect(jobs.shift.call).to include(success: true, status: :learned)
      expect(context_state[:domain_counts]).to be_empty
      tick = described_class.heartbeat
      expect(tick.dig(:results, :sensory_processing, :filtered, 0, :domain)).to eq('general')
    end
  end

  it 'preserves origin controls and the literal fallback when structured interpretation is unavailable' do
    [{ document: true }, { quoted: true }, { tool_call_id: 'call' }, { source: :service }].each do |options|
      expect(submit_prose(**options)).to include(observed: false, learned: false)
    end
    allow(Legion::LLM).to receive(:started?).and_return(false)
    expect(submit_prose).to include(observed: true, learned: false, interpreted: false)
    expect(calls).to be_empty
    expect(context_state[:threads]).to be_empty
    expect(context_state[:domain_counts]).to be_nil
  end
end
