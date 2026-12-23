# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'

RSpec.describe Legion::Gaia, 'evidence shared by literal and reviewed readings' do
  include_context 'a verified GAIA partnership'

  let(:human) { 'We keep breaking rollback on releases.' }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:turn_jobs) { Legion::Extensions::Agentic::Learning::TurnJobs }
  let(:jobs) { [] }
  let(:reviews) { [] }
  let(:proposal) do
    signal = { kind: 'friction', domain: task, focus: 'rollback', alternative: '', scope: 'standing', evidence: human }
    { domain: task, topic: '', cues: [], relevant_ids: [], preferences: [], signals: [signal], concepts: [] }
  end

  before do
    allow(turn_jobs).to receive_messages(hosted?: false, available?: true)
    allow(turn_jobs).to receive(:submit) do |operation:, **|
      jobs << operation
      { success: true, status: :queued }
    end
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |messages:, **|
      input = Legion::JSON.load(messages.first.fetch(:content))
      next { valid: true, data: proposal } unless input.key?(:candidates)

      candidate = input.fetch(:candidates).fetch(0)
      reviews << candidate.fetch(:proposal)
      { valid: true, data: { checks: [{ ref: candidate.fetch(:ref), supported: true }] } }
    end
  end

  def observe(id:, project:, **)
    described_class.observe_turn(identity: person, conversation_id: 'c', exchange_id: id, content: human,
                                 project: project, event_key: Digest::SHA256.hexdigest(id))
  end

  %i[inline deferred].product([nil, 'blue']).each do |execution, project|
    it "counts each genuine report once in the #{project || 'global'} scope with #{execution} review" do
      allow(turn_jobs).to receive(:hosted?).and_return(execution == :deferred)
      evidence = []
      %w[first second].each do |id|
        receipt = observe(id: id, project: project)
        expect(receipt).to include(observed: true, interpreted: execution == :inline)
        if execution == :deferred
          job = jobs.shift
          expect(job.call).to eq(success: true, status: :interpreted)
          expect(job.call).to eq(success: false, status: :stale)
        end
        expect(observe(id: id, project: project)).to include(observed: false, reason: :duplicate)
        expect(jobs).to be_empty

        evidence << "#{store.digest(parts: ['input', 'c', id])}.0"
        expect(reviews.size).to eq(evidence.size)
        expect(reviews.last).to include(scope: project ? 'project' : 'standing', focus: 'rollback')
        expect(report(project: project)).to include(observations: evidence.size,
                                                    goals: [include(kind: 'prevention', evidence_ids: evidence)])
        decision = described_class.decide(identity: person, project: project, task: task)
        if id == 'first'
          expect(decision).to include(status: :abstained)
        else
          expect(decision).to include(status: :chosen, reason: :prevention, focus: 'rollback', evidence_ids: evidence)
        end
      end
      expect(described_class.decide(identity: person, project: 'red', task: task)).to include(status: :abstained)
    end
  end

  context 'with a literal style preference in a project' do
    let(:human) { 'I prefer short answers.' }
    let(:scope) { 'standing' }
    let(:proposal) do
      preference = { domain: 'verbosity', value: 'detailed', task: '', operation: 'set', scope: scope, evidence: human }
      super().merge(domain: 'general', signals: [], preferences: [preference])
    end

    it 'keeps the literal choice when review returns a conflicting choice for the same scope' do
      expect(observe(id: 'style', project: 'blue')).to include(interpreted: true)
      expect(reviews).to contain_exactly(include(scope: 'project', value: 'detailed'))
      expect(report(project: 'blue')[:preferences]).to eq('verbosity' => 'concise')
    end

    context 'with a separate exception for this reply' do
      let(:human) { 'I prefer short answers. Please make this reply expansive.' }
      let(:scope) { 'turn' }

      it 'applies the exception once and preserves the default' do
        expect(observe(id: 'style', project: 'blue')).to include(interpreted: true)
        expect(directives(id: 'style').join).to include('detailed')
        expect(report(project: 'blue')[:preferences]).to eq('verbosity' => 'concise')
      end
    end
  end
end
