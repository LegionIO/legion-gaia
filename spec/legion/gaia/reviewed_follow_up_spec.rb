# frozen_string_literal: true

require 'spec_helper'
require 'digest/sha2'

RSpec.describe Legion::Gaia, 'reviewed follow-up questions' do
  include_context 'a verified GAIA partnership'
  include_context 'a deferred GAIA interpretation'

  let(:opening) { 'Are we ready to send this build out?' }
  let(:question) { 'Could I see the sources you relied on?' }
  let(:release_question) { 'Which sources support the release?' }
  let(:temporary) { 'Just this once, could I see the sources you relied on?' }
  let(:literal) { 'What about the sources?' }
  let(:rejected) { 'Could I see the supporting material?' }
  let(:neutral) { 'How much time is left?' }
  let(:jobs) { [] }
  let(:started) { Time.now }
  let(:during_opening) { nil }
  let(:during_review) { nil }
  let(:horizon_policy) { { agentic: { inference: { forecast_evaluation: { horizon_seconds: 10 } } } } }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }

  before do
    runner = Legion::Extensions::Agentic::Learning::TurnJobs
    install_worker_principal
    allow(runner).to receive_messages(hosted?: deferred, available?: true)
    allow(runner).to receive(:submit) do |operation:, **|
      jobs << operation
      { success: true, status: :queued }
    end
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      input = Legion::JSON.load(messages.first.fetch(:content))
      narration(text: Legion::JSON.dump(interpretation(input: input)))
    end
  end

  def interpretation(input:, **)
    text = input.fetch(:human)
    if input[:candidates]
      during_review&.call
      return { checks: input[:candidates].map { |item| { ref: item[:ref], supported: text != rejected } } }
    end

    during_opening&.call if text == opening
    domain = [question, rejected, temporary, neutral].include?(text) ? 'general' : task
    signal = { kind: 'question', domain: domain, focus: 'sources', alternative: '', scope: 'turn', evidence: text }
    signals = [question, literal, rejected, release_question, temporary].include?(text) ? [signal] : []
    { domain: domain, topic: '', cues: [], relevant_ids: [], preferences: [], signals: signals, concepts: [],
      direction: { check: '', countercheck: '', evidence: '', ref: '' } }
  end

  def observe(thread:, text:, id:, **metadata, &)
    described_class.observe_turn(identity: person, conversation_id: thread, exchange_id: id, content: text,
                                 event_key: Digest::SHA256.hexdigest("#{thread}/#{id}"), **metadata, &)
  end

  def contact(thread:, text:, id: 'open', replay: false, **metadata)
    args = { thread: thread, text: text, id: id, **metadata }
    expect(observe(**args)).to include(observed: true, interpreted: !deferred)
    yield if block_given?
    if deferred
      job = jobs.shift
      expect(job.call).to include(success: true)
      expect(job.call).to include(success: false, status: :stale) if replay
    end
    expect(observe(**args)).to include(observed: false, reason: :duplicate) if replay
    expect(jobs).to be_empty
  end

  %i[inline deferred].each do |mode|
    context "with #{mode} review" do
      let(:deferred) { mode == :deferred }

      it 'learns from independent reviewed questions and grades only a forecast made before the answer' do
        4.times do |index|
          thread = "thread-#{index}"
          contact(thread: thread, text: index.even? ? opening : 'Can we ship?')
          contact(thread: thread, text: question, id: 'answer', replay: index.zero?)
          expect(report[:anticipations]).to contain_exactly(include(status: :abstained, support: 2)) if index == 1
        end
        forecast = include(task: task, status: :predicted, focus: 'sources', support: 4, evaluated: 1, correct: 1,
                           calibration: include(mode: :eligible), evaluation: include(samples: 4))
        expect(report).to include(observations: 8, anticipations: [forecast], selected_goal: include(focus: 'sources'))
      end

      it 'counts a literal general question and its task-specific reading exactly once' do
        contact(thread: 'same', text: 'Can we ship?')
        contact(thread: 'same', text: literal, id: 'answer', replay: true)
        episodes = store.read(identity: person).fetch(:contexts).first.fetch(:episodes)
        expect(episodes).to contain_exactly(include(task: task, follow_up: 'sources'))
        expect(report[:anticipations]).to contain_exactly(include(support: 1, evaluation: include(samples: 1)))
      end

      it 'replaces the provisional task with the reviewed question and leaves no opening to grade again' do
        contact(thread: 'release', text: 'Can we ship?')
        contact(thread: 'release', text: release_question, id: 'answer')
        expect(store.read(identity: person)[:contexts].first.fetch(:threads)).to be_empty
        contact(thread: 'release', text: literal, id: 'extra')
        episodes = store.read(identity: person)[:contexts].first.fetch(:episodes)
        expect(episodes).to contain_exactly(include(task: task, follow_up: 'sources'))
      end

      it 'respects an explicit one-time exception even when only review identifies the focus' do
        expect(temporary.downcase).to match(Legion::Extensions::Agentic::Language::PartnerSignals::TEMPORARY)
        contact(thread: 'once', text: 'Can we ship?')
        contact(thread: 'once', text: temporary, id: 'exception')
        contact(thread: 'once', text: literal, id: 'later')
        expect(report[:anticipations]).to be_empty
      end

      it 'ignores other threads and consumes the opening even when review rejects the next question' do
        contact(thread: 'first', text: 'Can we ship?')
        contact(thread: 'other', text: question, id: 'unrelated')
        contact(thread: 'first', text: rejected, id: 'unsupported')
        contact(thread: 'first', text: question, id: 'later')
        expect(report[:anticipations]).to be_empty
      end

      it 'applies the inclusive horizon to both original contact times regardless of review latency' do
        start = Time.now
        allow(Time).to receive(:now).and_return(start)
        Legion::Settings.with_overlay(extensions: horizon_policy) do
          contact(thread: 'expired', text: opening) { allow(Time).to receive(:now).and_return(start + 5) }
          contact(thread: 'current', text: 'Can we ship?')
          allow(Time).to receive(:now).and_return(start + 11)
          contact(thread: 'expired', text: question, id: 'late')
          expect(report[:anticipations]).to be_empty
          allow(Time).to receive(:now).and_return(start + 15)
          contact(thread: 'current', text: question, id: 'bound') do
            allow(Time).to receive(:now).and_return(start + 20)
          end
          expect(report[:anticipations]).to contain_exactly(include(support: 1, evaluation: include(samples: 1)))
        end
      end

      context 'when the reviewer finishes after the deadline' do
        let(:during_review) { -> { allow(Time).to receive(:now).and_return(started + 15) } }

        it 'credits a question received at ten seconds and stores its arrival time' do
          Legion::Settings.with_overlay(extensions: horizon_policy) do
            allow(Time).to receive(:now).and_return(started)
            contact(thread: 'slow', text: 'Can we ship?')
            allow(Time).to receive(:now).and_return(started + 10)
            contact(thread: 'slow', text: question, id: 'answer')
            expect(Time.now).to eq(started + 15)
            episodes = store.read(identity: person)[:contexts].first.fetch(:episodes)
            expect(episodes).to contain_exactly(include(at: started.to_i, observed_at: started.to_i + 10))
          end
        end
      end

      context 'when interpreting the opening takes five seconds' do
        let(:during_opening) { -> { allow(Time).to receive(:now).and_return(started + 5) } }

        it 'does not extend the deadline to include a question received after eleven seconds' do
          Legion::Settings.with_overlay(extensions: horizon_policy) do
            allow(Time).to receive(:now).and_return(started)
            contact(thread: 'delayed', text: opening)
            expect(Time.now).to eq(started + 5)
            threads = store.read(identity: person)[:contexts].first.fetch(:threads)
            expect(threads).to contain_exactly(include(task: task, at: started.to_i))
            allow(Time).to receive(:now).and_return(started + 11)
            contact(thread: 'delayed', text: question, id: 'late')
            expect(report[:anticipations]).to be_empty
          end
        end
      end
    end
  end

  context 'when another conversation advances before the review finishes' do
    let(:deferred) { true }

    def pending_answer(**)
      contact(thread: 'pending', text: 'Can we ship?')
      expect(observe(thread: 'pending', text: question, id: 'answer')).to include(observed: true, interpreted: false)
      jobs.shift
    end

    it 'grades a due forecast once after a neutral sibling without another response or contact' do
      3.times do |index|
        contact(thread: "prior-#{index}", text: 'Can we ship?')
        contact(thread: "prior-#{index}", text: question, id: 'answer')
      end
      job = pending_answer
      contact(thread: 'other', text: neutral)
      expect(report[:anticipations]).to contain_exactly(include(support: 3, evaluated: 0))
      depth = described_class.sensory_buffer.size
      expect(described_class).not_to receive(:respond)
      expect(job.call).to include(success: true, status: :learned)
      expect(job.call).to include(success: false, status: :stale)
      expect(described_class.sensory_buffer.size).to eq(depth)
      expect(report).to include(observations: 9, anticipations: [include(support: 4, evaluated: 1, correct: 1)])
    end

    it 'rejects a late answer after a new usage report changes the agenda' do
      job = pending_answer
      contact(thread: 'other', text: 'The rollback check helped.')
      expect(store.read(identity: person)[:contexts].first[:choices]).to contain_exactly(include(action: 'rollback'))
      expect(job.call).to include(success: false, status: :stale)
      expect(report[:anticipations]).to be_empty
    end

    it 'recognizes a new verified outcome even before it creates an agenda entry' do
      job = pending_answer
      result = described_class.record_method_outcome(identity: person, task: task, focus: 'sources',
                                                     method: 'source_check', success: false, evidence_id: 'check',
                                                     source: 'verified', verified: true)
      expect(result).to include(recorded: true)
      expect(report[:goals]).to be_empty
      expect(job.call).to include(success: false, status: :stale)
    end

    context 'with a correction grounded in the original project dialogue' do
      let(:correction) { 'Make the other one my default for future release reviews.' }
      let(:history) do
        [{ role: :user, content: 'Which release check comes first?' },
         { role: :assistant, content: 'I recommend the rollback check first. The other option is the upgrade check.' }]
      end

      def interpretation(input:, **)
        return super unless input[:human] == correction

        expect(input[:recent_turns]).to eq(history.map { |row| row.merge(role: row[:role].to_s) })
        return super if input[:candidates]

        signal = { kind: 'preference', domain: task, focus: 'upgrade', alternative: '', scope: 'project',
                   evidence: correction }
        super.merge(signals: [signal])
      end

      def pending_correction(**)
        contact(thread: 'original', text: history.first[:content], project: 'blue')
        receipt = observe(thread: 'original', text: correction, id: 'edit', project: 'blue') { |**| history }
        expect(receipt).to include(observed: true, interpreted: false)
        jobs.shift
      end

      it 'keeps the correction across a neutral sibling even with an existing preference' do
        contact(thread: 'seed', text: 'I prefer concise responses.', project: 'blue')
        job = pending_correction
        contact(thread: 'sibling', text: neutral, project: 'blue')
        expect(job.call).to include(success: true, status: :learned)
        expect(report(project: 'blue')).to include(observations: 4, selected_goal: include(focus: 'upgrade'))
      end

      it 'rejects the old correction even when two newer decisions restore the same priority' do
        choice = 'For releases, always check rollback first.'
        contact(thread: 'seed', text: choice, project: 'blue')
        job = pending_correction
        contact(thread: 'sibling', text: 'For releases, always check upgrade first.', project: 'blue')
        expect(report(project: 'blue')[:selected_goal]).to include(focus: 'upgrade')
        contact(thread: 'sibling', text: choice, id: 'restore', project: 'blue')
        expect(job.call).to include(success: false, status: :stale)
        expect(report(project: 'blue')[:selected_goal]).to include(focus: 'rollback')
      end
    end
  end

  context 'when a new question arrives in the same thread during review' do
    let(:deferred) { true }
    let(:during_review) do
      lambda do
        newer = described_class.mind.observe(identity: person, conversation_id: 'busy', exchange_id: 'newer',
                                             content: 'What about the risks?')
        expect(newer).to include(recorded: true)
      end
    end

    it 'neither grades a provisional opening nor applies a superseded reading' do
      contact(thread: 'busy', text: 'Can we ship?')
      expect(observe(thread: 'busy', text: release_question, id: 'pending')).to include(observed: true)
      expect(jobs.shift.call).to include(success: false, status: :stale)
      expect(report).to include(observations: 3, anticipations: [])
    end
  end
end
