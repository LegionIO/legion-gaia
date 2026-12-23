# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'

RSpec.describe Legion::Gaia, 'reviewed human prose' do
  include_context 'a verified GAIA partnership'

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
    allow(runner).to receive_messages(hosted?: pending, available?: true)
    allow(runner).to receive(:submit) do |operation:, **|
      jobs << operation
      { success: true, status: :queued }
    end
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |messages:, **|
      input = Legion::JSON.load(messages.last.fetch(:content))
      calls << input
      { valid: true, data: interpretation(input: input) }
    end
  end

  def interpretation(input:, **)
    human = input.fetch(:human)
    if input[:candidates]
      return { checks: input[:candidates].map { |row| { ref: row[:ref], supported: row[:evidence] == human } } }
    end

    turn = { domain: task, topic: topic, cues: %w[release migration], relevant_ids: [],
             preferences: [], signals: [], concepts: [] }
    if human == question
      turn[:signals] << { kind: 'question', focus: 'rollback', domain: task, alternative: '',
                          scope: 'turn', evidence: human }
    elsif claim
      turn[:concepts] << { kind: 'need', topic: topic, value: claim, action: 'assert', scope: 'standing',
                           ref: '', cues: turn[:cues], source: 'explicit', confidence: 0.93, evidence: human }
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
          expect(advice(id: 'opening')[:partner_context_items]).to include(include(kind: 'fact',
                                                                                   text: a_string_including(claim)))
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
            expect(submit_prose).to include(observed: true, learned: false, evidence_changes: [])
            expect(jobs.shift.call).to include(status: :interpreted) if pending
            expect(context_state[:threads]).to be_empty
            expect(context_state[:domain_counts]).to be_nil
            expect(report).to include(concepts: [], hypotheses: [], anticipations: [])
          end
        end
      end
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
