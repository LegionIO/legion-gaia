# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'

RSpec.describe Legion::Gaia, 'evidence shared by literal and reviewed readings' do
  include_context 'a verified GAIA partnership'
  include_context 'a deferred GAIA interpretation'

  let(:human) { 'We keep breaking rollback on releases.' }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:turn_jobs) { Legion::Extensions::Agentic::Learning::TurnJobs }
  let(:jobs) { [] }
  let(:reviews) { [] }
  let(:approved) { true }
  let(:proposal) do
    signal = { kind: 'friction', domain: task, focus: 'rollback', alternative: '', scope: 'standing', evidence: human }
    { domain: task, topic: '', cues: [], relevant_ids: [], preferences: [], signals: [signal], concepts: [],
      direction: { check: '', countercheck: '', evidence: '', ref: '' } }
  end

  before do
    install_worker_principal
    allow(turn_jobs).to receive_messages(hosted?: false, available?: true)
    allow(turn_jobs).to receive(:submit) do |operation:, **|
      jobs << operation
      { success: true, status: :queued }
    end
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      input = Legion::JSON.load(messages.first.fetch(:content))
      next narration(text: Legion::JSON.dump(proposal)) unless input.key?(:candidates)

      checks = input.fetch(:candidates).map do |candidate|
        reviews << candidate.fetch(:proposal)
        { ref: candidate.fetch(:ref), supported: approved }
      end
      narration(text: Legion::JSON.dump(checks: checks))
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

  context 'when an earlier literal reading covers only part of the turn' do
    let(:human) { "I prefer markdown. I prefer concise answers. #{change}" }
    let(:change) { 'I now prefer detailed answers.' }
    let(:citation) { change }
    let(:proposal) do
      setting = { domain: 'verbosity', value: 'detailed', task: '', operation: 'set',
                  scope: 'standing', evidence: citation }
      super().merge(domain: 'general', signals: [], preferences: [setting])
    end

    it 'uses the reviewed correction and retains an independent format in the project' do
      allow(turn_jobs).to receive(:hosted?).and_return(true)
      expect(observe(id: 'revised', project: 'blue')).to include(interpreted: true)
      expect(jobs).to be_empty
      expect(reviews).to contain_exactly(include(value: 'detailed', scope: 'project'))
      expect(directives(id: 'revised').join).to include('detailed', 'markdown')
      restart
      expect(report(project: 'blue')[:preferences]).to eq('verbosity' => 'detailed', 'format' => 'markdown')
      expect(report(project: 'red')[:preferences]).to be_empty
    end

    context 'when a separate preference follows the correction' do
      let(:human) { "I prefer concise answers. #{change} I prefer markdown." }
      let(:proposal) do
        original = super()
        format = { domain: 'format', value: 'markdown', operation: 'set', task: '',
                   scope: 'standing', evidence: 'I prefer markdown.' }
        original.merge(preferences: [format, *original[:preferences]])
      end

      it 'uses the order of human clauses regardless of the proposal order' do
        observe(id: 'ordered', project: nil)
        expect(report[:preferences]).to eq('verbosity' => 'detailed', 'format' => 'markdown')
      end
    end

    context 'with an independent veto' do
      let(:approved) { false }

      it 'does not adopt the proposed alternative' do
        observe(id: 'denied', project: nil)
        expect(reviews).to contain_exactly(include(value: 'detailed'))
        expect(report[:preferences]).to eq('verbosity' => 'concise', 'format' => 'markdown')
      end
    end

    context 'with an incomplete quote' do
      let(:citation) { 'prefer detailed answers' }

      it 'keeps the literal choice even under a positive vote' do
        observe(id: 'fragment', project: nil)
        expect(report[:preferences]).to include('verbosity' => 'concise')
      end
    end

    context 'when review broadens a temporary exception' do
      let(:change) { 'For this reply, I now prefer detailed answers.' }

      it 'never turns the temporary wording into a standing preference' do
        observe(id: 'temporary', project: nil)
        expect(report[:preferences]).to include('verbosity' => 'concise')
      end
    end

    context 'when a literal setting is revoked' do
      let(:human) { "Forget my verbosity preference. #{change}" }

      it 'never replaces the revocation with a proposed value' do
        observe(id: 'veto', project: nil)
        expect(report[:preferences]).to be_empty
      end
    end

    context 'when the complete final instruction disagrees with the model' do
      let(:change) { 'Actually, I prefer terse answers instead.' }

      it 'trusts the final literal choice' do
        observe(id: 'contrary', project: nil)
        expect(report[:preferences]).to include('verbosity' => 'terse')
      end
    end
  end

  context 'when a preferred method changes' do
    let(:human) { "For code reviews, I prefer tests. #{change}" }
    let(:change) { 'For code reviews, I now prefer performance.' }
    let(:proposal) do
      signal = { domain: 'code_review', kind: 'preference', focus: 'performance',
                 alternative: '', scope: 'standing', evidence: change }
      super().merge(domain: 'code_review', signals: [signal])
    end

    it 'makes the same choice for the current response and the next one' do
      expect(observe(id: 'priority', project: nil)).to include(interpreted: true)
      expect(directives(id: 'priority')).to contain_exactly(include('Prioritize performance'))
      expect(report[:selected_goal]).to include(focus: 'performance', explicit: true)
    end

    context 'when review declines the proposed replacement' do
      let(:approved) { false }
      let(:human) { "For code reviews, I prefer tests. I changed my mind. #{change}" }

      it 'withholds the disputed focus for this turn without reinforcing or replacing the active priority' do
        submit(text: 'For code reviews, I prefer tests.', project: 'blue')
        before = report(project: 'blue').fetch(:selected_goal)
        allow(turn_jobs).to receive(:hosted?).and_return(true)
        expect(observe(id: 'declined', project: 'blue')).to include(interpreted: true, evidence_changes: [])
        expect(reviews).to contain_exactly(include(domain: 'code_review', focus: 'performance', scope: 'project'))
        expect(directives(id: 'declined')).to be_empty
        expect(jobs).to be_empty
        restart
        expect(report(project: 'blue')[:selected_goal]).to eq(before)
        submit(text: 'Review this patch.', project: 'blue', id: 'next')
        expect(directives(id: 'next')).to contain_exactly(a_string_including('Prioritize tests'))
      end

      context 'with a separate literal format' do
        let(:human) { "I prefer markdown. #{super()}" }

        it 'keeps the format without creating a first priority' do
          expect(observe(id: 'format', project: nil)).to include(evidence_changes: [:preferences])
          expect(report).to include(selected_goal: nil, preferences: { 'format' => 'markdown' })
        end
      end

      context 'with a literal veto' do
        let(:human) { "For code reviews, stop checking tests. #{change}" }

        it 'keeps the explicit rejection' do
          observe(id: 'veto', project: nil)
          expect(report[:vetoes]).to include(include(domain: 'code_review', focus: 'tests'))
        end
      end
    end

    context 'with a conflicting domain on a reviewed correction' do
      let(:proposal) do
        original = super()
        original.merge(signals: [original[:signals].first.merge(domain: 'release_review')])
      end

      it 'does not redirect a code review correction into a release priority' do
        observe(id: 'wrong-task', project: nil)
        expect(reviews).to contain_exactly(include(domain: 'release_review'))
        expect(described_class.decide(identity: person, task: 'release_review')).to include(status: :abstained)
        expect(directives(id: 'wrong-task')).to contain_exactly(include('Prioritize tests'))
      end
    end

    context 'with a conflicting queued proposal about the same literal choice' do
      let(:change) { 'For code reviews, I prefer tests.' }
      let(:human) { change }

      it 'prevents a late competing preference from overriding the direct one' do
        allow(turn_jobs).to receive(:hosted?).and_return(true)
        expect(observe(id: 'delayed', project: nil)).to include(interpreted: false)
        expect(jobs.size).to eq(1)
        expect(jobs.first.call).to include(success: true, status: :interpreted)
        expect(jobs.first.call).to include(success: false, status: :stale)
        expect(report[:selected_goal]).to include(focus: 'tests')
      end
    end
  end
end
