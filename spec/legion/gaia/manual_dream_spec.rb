# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/language/narrator'
require 'legion/extensions/agentic/language/runners/dream'
require 'legion/extensions/agentic/self/reflection'
require 'legion/extensions/tick/helpers/heartbeat'

RSpec.describe Legion::Gaia, 'owner-requested dream review' do
  include_context 'a verified GAIA partnership'

  let(:scope) { { identity: person, project: 'red' } }
  let(:timer) { Legion::Extensions::Tick::Helpers::Heartbeat }
  let(:policy) { Legion::Settings[:extensions][:tick] }
  let(:jobs) { [] }
  let(:delivered) { [] }

  before do
    @now = Time.at(Time.now.to_i + 1, 123_456, :microsecond).utc
    allow(Time).to receive(:now) { @now }
    stub_const('Legion::Dispatch', Module.new)
    stub_const('Legion::Ingress', Module.new)
    allow(Legion::Dispatch).to receive(:submit) do |&job|
      expect(db.in_transaction?).to be(false)
      jobs << job
      true
    end
    allow(Legion::Ingress).to receive(:run) do |runner_class:, function:, payload:, **options|
      expect(runner_class).to eq(Legion::Extensions::Agentic::Language::Runners::Dream)
      expect(function).to eq('review')
      expect(options).to include(source: 'lex-tick', generate_task: true, check_subtask: false)
      expect(payload).to match(args: { operation_id: a_string_matching(/\A[0-9a-f]{64}\z/) })
      delivered << payload
      runner_class.review(**payload.fetch(:args))
    end
    allow(Legion::LLM).to receive(:chat) do |caller:, **|
      expect(caller[:extension]).to eq('lex-agentic-language')
      expect(db.in_transaction?).to be(false)
      narration(text: 'Check one synthetic record against the previous reader.')
    end
  end

  def request(**)
    result = described_class.request_dream_review(**scope, **)
    expect(result.keys).to contain_exactly(:requested, :status, :reason, :next_due_at)
    result
  end

  def teach
    submit(text: 'For releases, always check rollback first.', project: scope.fetch(:project))
    allow(Legion::LLM).to receive(:started?).and_return(true)
    described_class.registry.tick_host_for(identity: person)
  end

  def due
    host = teach
    @now += policy.fetch(:active_timeout)
    expect(described_class.heartbeat).to include(scheduled_mode: :sentinel)
    @now += policy.fetch(:sentinel_to_dream_threshold) - policy.fetch(:active_timeout)
    host
  end

  it 'never creates a clock, drains pending input or advances a mode for an early request' do
    expect(request).to include(requested: false, status: :not_due, reason: :no_signal)
    host = teach
    before = host.tick_status
    expect(request(project: 'blue')).to include(requested: false, reason: :no_signal)
    expect(request(identity: 'another')).to include(requested: false, reason: :no_signal)
    expect(request(project: '')).to include(requested: false, status: :unavailable, reason: :invalid_project)
    expect(request(force: true, mode: :dormant_active)).to include(
      requested: false, status: :not_due, reason: :idle_threshold,
      next_due_at: (@now + policy[:sentinel_to_dream_threshold]).iso8601(6)
    )
    @now += policy[:sentinel_to_dream_threshold]
    expect(report(project: 'red').dig(:activity, :dream)).to include(status: :waiting, reason: :transition_pending)
    expect(request).to include(requested: false, status: :not_due, reason: :transition_pending)
    expect(host.tick_status).to eq(before)
    expect(jobs).to be_empty
    expect(Legion::LLM).not_to have_received(:chat)
  end

  it 'uses the selected due host and issues one ordinary opaque Language job' do
    host = due
    expect(described_class.registry).not_to receive(:next_idle_context)
    expect(host).not_to receive(:set_mode)
    expect(request(principal: 'untrusted', operation_id: 'untrusted', force: true)).to eq(
      requested: true, status: :queued, reason: :queued, next_due_at: (@now + policy[:dream_retry_interval]).iso8601(6)
    )
    expect(request).to include(requested: false, status: :not_due, reason: :in_flight)
    expect(jobs.size).to eq(1)
    expect(Legion::LLM).not_to have_received(:chat)
    expect(jobs.shift.call).to eq(success: true, status: :reviewed)
    expect(delivered.size).to eq(1)
    expect(Legion::LLM).to have_received(:chat).once
    expect(request).to include(requested: false, reason: :backoff,
                               next_due_at: (@now + policy[:dream_backoff_interval]).iso8601(6))
  end

  it 'keeps a queued human turn ahead of review without consuming that signal' do
    due
    allow(Legion::LLM).to receive(:started?).and_return(false)
    accepted = described_class.observe_turn(**scope, conversation_id: 'c', exchange_id: 'new',
                                                     content: 'For releases, always check upgrade first.')
    expect(accepted).to include(observed: true)
    allow(Legion::LLM).to receive(:started?).and_return(true)
    expect(request).to include(requested: false, status: :not_due, reason: :pending_input)
    expect(jobs).to be_empty
    expect(described_class.heartbeat).to include(identity: person, exchange_id: 'new', mode: :full_active)
  end

  it 'reserves one review across concurrent requests and lets new input supersede a stale retry' do
    due
    results = Array.new(3) { Thread.new { described_class.request_dream_review(**scope) } }.map(&:value)
    expect(results.map { |row| row[:reason] }).to contain_exactly(:queued, :in_flight, :in_flight)
    expect(jobs.length).to eq(1)
    allow(Legion::LLM).to receive(:started?).and_return(false)
    observed = described_class.observe_turn(**scope, conversation_id: 'c', exchange_id: 'correction',
                                                     content: 'For releases, always check upgrade first.')
    expect(observed).to include(observed: true)
    allow(Legion::LLM).to receive(:started?).and_return(true)
    expect(jobs.shift.call).to include(success: false, status: :stale)
    expect(described_class.heartbeat).to include(exchange_id: 'correction')
    Legion::Settings.with_overlay(extensions: { tick: { dream_retry_interval: 3600 } }) do
      expect(request).to include(reason: :idle_threshold,
                                 next_due_at: (@now + policy[:sentinel_to_dream_threshold]).iso8601(6))
    end
    expect(Legion::LLM).not_to have_received(:chat)
  end

  it 'returns immediately without changing the clock while an ordinary tick is admitted' do
    host = due
    before = host.idle_clock
    described_class.send(:with_tick_admission) do
      expect(request).to eq(requested: false, status: :not_due, reason: :in_flight, next_due_at: nil)
    end
    expect(host.idle_clock).to eq(before)
    expect(jobs).to be_empty
    expect(request).to include(requested: true, status: :queued)
    expect(jobs.shift.call).to eq(success: true, status: :reviewed)
  end

  it 'checks disabled state, provider readiness and the exact registered operator before admission' do
    host = due
    before = host.idle_clock
    Legion::Settings.with_overlay(extensions: { tick: { enabled: false } }) do
      expect(request).to include(requested: false, reason: :disabled)
    end
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
      expect(request).to include(requested: false, reason: :learning_paused)
    end
    Legion::Settings.with_overlay(llm: { enabled: false }) do
      expect(request).to include(requested: false, reason: :provider_unavailable)
    end
    registered = timer.operation
    begin
      timer.bind!(operation: -> { raise 'replacement' })
      expect(request).to include(requested: false, status: :unavailable, reason: :scheduler_unavailable)
    ensure
      timer.bind!(operation: registered)
    end
    expect(host.idle_clock).to eq(before)
    expect(jobs).to be_empty
    expect(Legion::LLM).not_to have_received(:chat)
  end

  [[:timer, { tick: { enabled: false } }],
   [:journal, { agentic: { language: { narrator: { max_journal_size: 0 } } } }]].each do |name, config|
    it "rechecks a disabled #{name} after admission and before invoking the narrator" do
      host = due
      expect(request).to include(requested: true, status: :queued)
      Legion::Settings.with_overlay(extensions: config) do
        expect(jobs.shift.call).to eq(success: false, status: :stale)
      end
      expect(Legion::LLM).not_to have_received(:chat)
      expect(host.idle_clock[:last_dream_completed_at]).to be_nil
      expect(report(project: 'red').dig(:activity, :dream)).to include(reviews: 0, last_outcome: :deferred)
    end
  end

  it 'backs off a rejected handoff and restores the same earlier retry without another signal' do
    due
    allow(Legion::Dispatch).to receive(:submit).and_return(false)
    expect(request).to include(requested: false, status: :unavailable, reason: :rejected)
    expect(delivered).to be_empty
    expect(request).to include(requested: false, reason: :backoff)
    restart
    allow(Legion::Dispatch).to receive(:submit) { |&job| jobs << job }
    @now += policy[:dream_retry_interval] - 1
    expect(request).to include(requested: false, reason: :backoff)
    @now += 1
    expect(request).to include(requested: true, status: :queued)
    expect(jobs.shift.call).to eq(success: true, status: :reviewed)
    expect(Legion::LLM).to have_received(:chat).once
  end
end
