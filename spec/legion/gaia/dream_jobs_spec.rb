# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/language/narrator'
require 'legion/extensions/agentic/language/runners/dream'
require 'legion/extensions/agentic/self/reflection'

RSpec.describe Legion::Gaia, 'private Language jobs' do
  include_context 'a verified GAIA partnership'

  let(:runner) { Legion::Extensions::Agentic::Language::Runners::Dream }
  let(:host) { described_class.registry.tick_host_for(identity: person) }
  let(:entered) { Queue.new }
  let(:release) { Queue.new }
  let(:submitted) { [] }
  let(:discards) { [] }

  before do
    submit(text: 'For releases, always check rollback first.')
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat) do |caller:, message: nil, messages: nil, **|
      expect(caller).to include(extension: 'lex-agentic-language')
      expect(db.in_transaction?).to be(false)
      prompt = narrator_prompt(message:, messages:)
      entered << Legion::JSON.load(prompt)
      raise 'test narration stalled' unless release.pop(timeout: 5)

      narration(text: 'Check a synthetic record with an older reader.')
    end
  end

  def schedule(accepted: true)
    described_class.registry.tick_host_for(identity: person).set_mode(mode: :dormant_active)
    result = described_class.heartbeat(schedule_dream: true) do |**operation, &discard|
      submitted << operation
      discards << discard
      accepted
    end
    expect(result.dig(:results, :dream_narration)).to include(status: :deferred, reason: :pending_journal)
    expect(submitted.last).to match(kind: :dream, operation_id: a_string_matching(/\A[0-9a-f]{64}\z/))
    submitted.last.fetch(:operation_id)
  end

  it 'rebuilds local narrative history on a new boot without sending it to Dispatch or the task result' do
    first = 'Check a synthetic record with an older reader.'
    release << true
    expect(runner.review(operation_id: schedule)).to eq(success: true, status: :reviewed)
    expect(entered.pop(timeout: 1)[:previous_narrations]).to be_empty
    restart
    allow(Legion::LLM).to receive(:chat) do |message: nil, messages: nil, **|
      prompt = narrator_prompt(message:, messages:)
      expect(Legion::JSON.load(prompt).fetch(:previous_narrations)).to eq([first])
      narration(text: 'Compare the observed result with the expected result.')
    end
    result = runner.review(operation_id: schedule)
    expect(result).to eq(success: true, status: :reviewed)
    expect(Legion::JSON.dump([submitted, result, report])).not_to include(first)
    expect(report[:observations]).to eq(1)
    expect(report.dig(:activity, :dream, :reviews)).to eq(2)
  end

  it 'keeps an overdue personal review due while the host discovers its narrator' do
    restart
    described_class.heartbeat
    registry = described_class.registry
    owner = registry.tick_host_for(identity: person)
    owner.set_mode(mode: :dormant_active)
    before = owner.idle_clock
    handlers = registry.phase_handlers_for(identity: person)
    allow(registry).to receive(:phase_handlers_for).and_call_original
    allow(registry).to receive(:phase_handlers_for).with(identity: person).and_return(handlers.except(:dream_narration))

    Legion::Settings.with_overlay(client: { ready: false }) do
      described_class.heartbeat(schedule_dream: true) do |**job|
        expect(job[:kind]).not_to eq(:dream)
        false
      end
    end
    expect(owner.idle_clock).to eq(before)
    expect(entered).to be_empty

    allow(registry).to receive(:phase_handlers_for).with(identity: person).and_return(handlers)
    described_class.heartbeat(schedule_dream: true) { |**job| submitted << job }
    expect(submitted).to contain_exactly(include(kind: :dream))
    release << true
    expect(runner.review(operation_id: submitted.first[:operation_id])).to eq(success: true, status: :reviewed)
    expect(entered.size).to eq(1)
  end

  def while_narrating(id:)
    worker = Thread.new { runner.review(operation_id: id, task_id: 1) }
    begin
      prompt = entered.pop(timeout: 3)
      expect(prompt).not_to be_nil
      yield prompt
    ensure
      release << true
      worker.join
    end
    worker.value
  end

  it 'lets another person finish a heartbeat while the one-shot narrator is waiting' do
    id = schedule
    expect(entered).to be_empty
    expect(report.dig(:activity, :dream)).to include(status: :waiting, reason: :queued)
    outcome = while_narrating(id: id) do |prompt|
      discards.first.call
      expect(report.dig(:activity, :dream)).to include(status: :running, reason: :narrating)
      expect(prompt[:reflection]).to eq(tentative: true, field: 'next_checks', index: 0)
      expect(runner.review(operation_id: id)).to include(success: false, status: :stale)
      Legion::Settings.with_overlay(llm: { enabled: false }) do
        tick = submit(text: 'For releases, always check upgrade first.', user: 'second-reader')
        expect(tick).to include(identity: 'second-reader', mode: :full_active)
      end
    end
    expect(outcome).to eq(success: true, status: :reviewed)
    expect(host.idle_clock[:last_dream_completed_at]).to be_an(Integer)
    expect(report.dig(:activity, :dream)).to include(status: :waiting, reason: :backoff, reviews: 1)
    expect(runner.review(operation_id: id)).to include(success: false, status: :stale)
    expect(Legion::LLM).to have_received(:chat).once
  end

  it 'leaves the original clock deferred if Language detaches during the model call' do
    id = schedule
    outcome = while_narrating(id: id) do
      Legion::Extensions::Agentic::Language.bind_dream_review!(handler: nil)
    end
    expect(outcome).to eq(success: false, status: :stale)
    expect(host.idle_clock[:last_dream_completed_at]).to be_nil
    expect(report.dig(:activity, :dream)).to include(reason: :backoff, reviews: 0)
    expect(Legion::LLM).to have_received(:chat).once
  end

  it 'reports dream and work availability only for explicitly enabled learning switches' do
    clock = host.idle_clock
    baseline = report.fetch(:activity).slice(:dream, :work).transform_values { |row| row.slice(:status, :reason) }
    disabled = { status: :inactive, reason: :disabled }
    expect(baseline.values).not_to include(disabled)

    paused = {
      prepare_on_idle: { dream: disabled, work: disabled },
      understand_conversations: baseline.merge(dream: disabled),
      pursue_goals: baseline.merge(work: disabled)
    }
    paused.each do |flag, inactive|
      [true, false, 'false', 0].each do |value|
        activity = Legion::Settings.with_overlay(gaia: { learning: { flag => value } }) { report.fetch(:activity) }
        observed = activity.slice(:dream, :work).transform_values { |row| row.slice(:status, :reason) }
        expect(observed).to eq(value == true ? baseline : inactive)
      end
    end
    expect(host.idle_clock).to eq(clock)
    expect(Legion::LLM).not_to have_received(:chat)
  end

  it 'rejects a queued review if prepare_on_idle changes to a string' do
    id = schedule
    release << true
    Legion::Settings.with_overlay(gaia: { learning: { prepare_on_idle: 'false' } }) do
      expect(runner.review(operation_id: id)).to eq(success: false, status: :stale)
    end
    expect(Legion::LLM).not_to have_received(:chat)
    expect(host.idle_clock[:last_dream_completed_at]).to be_nil
    expect(report.dig(:activity, :dream, :reviews)).to eq(0)
  end

  it 'withholds the journal and completion clock when preparation stops at acknowledgment' do
    id = schedule
    release << true
    allow(host).to receive(:acknowledge_dream!).and_wrap_original do |acknowledge, **args, &save|
      acknowledge.call(**args) do |clock|
        Legion::Settings.with_overlay(gaia: { learning: { prepare_on_idle: false } }) { save.call(clock) }
      end
    end
    expect(runner.review(operation_id: id)).to eq(success: false, status: :stale)
    expect(Legion::LLM).to have_received(:chat).once
    expect(host.idle_clock[:last_dream_completed_at]).to be_nil
    expect(report.dig(:activity, :dream, :reviews)).to eq(0)
  end

  it 'discards a superseded check even if the correcting signal has already drained' do
    id = schedule
    outcome = while_narrating(id: id) do
      Legion::Settings.with_overlay(llm: { enabled: false }) do
        submit(text: 'For releases, always check upgrade first.')
      end
    end
    expect(outcome).to eq(success: false, status: :stale)
    expect(host.idle_clock[:last_dream_completed_at]).to be_nil
    expect(report.dig(:selected_goal, :focus)).to eq('upgrade')
  end

  it 'rejects dropped and previous-boot handles without automatic retries' do
    expect(runner.review(operation_id: schedule(accepted: false))).to include(success: false)
    id = schedule
    restart
    expect(runner.review(operation_id: id)).to include(success: false, status: :stale)
    expect(described_class.heartbeat[:identity]).to be_nil
    expect(Legion::LLM).not_to have_received(:chat)
  end

  it 'propagates provider failure, backs off that project and never awards mechanical credit' do
    failed = schedule
    original = Legion::LLM::ProviderError.new('synthetic provider failure')
    allow(Legion::LLM).to receive(:chat).and_raise(original)
    expect { runner.review(operation_id: failed) }.to(raise_error { |error| expect(error).to equal(original) })
    expect(runner.review(operation_id: failed)).to include(success: false, status: :stale)
    expect(host.idle_clock[:last_dream_completed_at]).to be_nil
    expect(report.dig(:activity, :dream)).to include(reason: :backoff, reviews: 0)
    Legion::Settings.with_overlay(llm: { enabled: false }) do
      tick = submit(text: 'For releases, always check upgrade first.', user: 'second-reader')
      expect(tick).to include(identity: 'second-reader', mode: :full_active)
    end
    restart
    expect(report.dig(:activity, :dream)).to include(reason: :backoff, reviews: 0)
    expect(report(user: 'second-reader').dig(:activity, :dream, :reason)).to eq(:idle_threshold)
  end

  it 'defers empty active provider output without committing an invented entry' do
    id = schedule
    allow(Legion::LLM).to receive(:chat).and_return(narration(text: ''))
    expect(runner.review(operation_id: id)).to eq(success: false, status: :deferred)
    expect(report.dig(:activity, :dream)).to include(reason: :backoff, reviews: 0)
    expect(host.idle_clock[:last_dream_completed_at]).to be_nil
    expect(host.idle_clock[:last_dream_deferred_at]).to be_an(Integer)
  end
end
