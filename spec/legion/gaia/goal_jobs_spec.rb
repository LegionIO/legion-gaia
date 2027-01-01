# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/executive/runners/goals'
require 'legion/extensions/tick/helpers/heartbeat'

RSpec.describe Legion::Gaia, 'local goal admission' do
  include_context 'a verified GAIA partnership'

  let(:runner) { Legion::Extensions::Agentic::Executive::Runners::Goals }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: agent) }
  let(:binding_helper) { Legion::Extensions::Tick::Helpers::Heartbeat }
  let(:pending) { [] }

  def queued
    described_class.heartbeat { |**job| pending << job }
  end

  def prepare_for(identity: person, project: nil)
    submit(text: 'For releases, always check rollback first.', user: identity, project: project)
  end

  def operation(identity: person, project: nil)
    key = project ? store.digest(parts: ['project', project]) : 'global'
    store.read(identity: identity)[:contexts].find { |row| row[:key] == key }[:goal_operation]
  end

  it 'submits only the opaque wake when the host has no RBAC service' do
    hide_const('Legion::Rbac')
    prepare_for
    binding_helper.operation.call { |**job| pending << job }
    expect(pending.fetch(0).keys).to contain_exactly(:tick, :started_at, :prepare_only, :operation_id)
    expect(runner.advance(**pending.first)).to include(success: true, status: :prepared)
  end

  it 'admits one runner and ignores a duplicate and a late dispatch release during preparation' do
    prepare_for
    release = nil
    binding_helper.operation.call do |**job, &callback|
      pending << job
      release = callback
      { success: true, status: :queued }
    end
    entered = Queue.new
    resume = Queue.new
    allow(described_class.mind).to receive(:prepare_next).and_wrap_original do |prepare, **options|
      entered << true
      raise 'preparation timed out' unless resume.pop(timeout: 8)

      prepare.call(**options)
    end
    job = pending.fetch(0)
    first = Thread.new { runner.advance(**job, task_id: 345) }
    expect(entered.pop(timeout: 4)).to be(true)
    release.call
    duplicate = Thread.new { runner.advance(**job, task_id: 346) }
    expect(duplicate.join(4)&.value).to include(success: false, status: :stale)
    expect(operation).to include(status: 'running', task_id: 345)
    resume << true
    expect(first.join(4)&.value).to include(success: true, status: :prepared)
    expect(operation).to include(status: 'prepared', task_id: 345)
    expect(report[:preparations].size).to eq(1)
  ensure
    resume&.push(true)
    first&.join(4)
    duplicate&.join(4)
  end

  it 'does not apply an admitted preparation to a correction committed before reservation' do
    prepare_for
    queued
    allow(described_class.mind).to receive(:prepare_next).and_wrap_original do |prepare, **options|
      submit(text: 'For releases, always check upgrade first.')
      prepare.call(**options)
    end
    expect(runner.advance(**pending.fetch(0))).to include(success: false, status: :stale)
    expect(report[:preparations]).to be_empty
    allow(described_class.mind).to receive(:prepare_next).and_call_original
    queued
    expect(runner.advance(**pending.fetch(1))).to include(success: true, status: :prepared)
    expect(report[:preparations].first[:focus]).to eq('upgrade')
  end

  it 'releases a failed admission for the next heartbeat without crediting it' do
    prepare_for
    queued
    allow(described_class).to receive(:update_goal_job).and_raise(IOError, 'interrupted write')
    expect { runner.advance(**pending.fetch(0)) }.to raise_error(IOError, 'interrupted write')
    expect(report[:preparations]).to be_empty
    allow(described_class).to receive(:update_goal_job).and_call_original
    queued
    expect(runner.advance(**pending.fetch(1))).to include(success: true, status: :prepared)
  end

  it 'waits from worker rejection, survives restart and retries once without assigning itself roles' do
    worker = stub_const('Legion::Rbac::Principal', Struct.new(:id, :type, keyword_init: true))
    now = Time.at(Time.now.to_i).utc
    allow(Time).to receive(:now) { now }
    prepare_for
    release = nil
    Legion::Settings.with_overlay(extensions: { agentic: { executive: { goal_management: { retry_seconds: 17 } } } }) do
      binding_helper.operation.call do |principal:, **job, &callback|
        expect(principal).to be_a(worker)
        expect(principal).to have_attributes(id: agent, type: :worker)
        pending << job
        release = callback
        { success: true, status: :queued }
      end
      now += 4
      release.call
      expect(operation).to include(status: 'rejected', at: now.to_i)
      expect(operation).not_to have_key(:principal)
      expect(report).to include(observations: 1, preparations: [])
      waiting = { status: :waiting, reason: :backoff, last_outcome: :rejected,
                  last_attempt_at: now.iso8601(6), next_due_at: (now + 17).iso8601(6) }
      expect(report.dig(:activity, :work)).to include(waiting)
      restart
      now += 16
      release.call
      expect(report.dig(:activity, :work)).to include(waiting)
      queued
      expect(pending.size).to eq(1)
      now += 1
      binding_helper.operation.call do |principal:, **job|
        expect(principal).to have_attributes(id: agent, type: :worker)
        pending << job
      end
    end
    expect(pending.size).to eq(2)
    expect(pending.last.fetch(:operation_id)).not_to eq(pending.first.fetch(:operation_id))
    expect(runner.advance(**pending.first)).to include(success: false, status: :stale)
    expect(runner.advance(**pending.last)).to include(success: true, status: :prepared)
    expect(report[:preparations].size).to eq(1)
    expect(report[:observations]).to eq(1)
  end

  it 'backs off a fast rejection before the queue returns without delaying another owner or a correction' do
    prepare_for
    binding_helper.operation.call do |**job, &release|
      pending << job
      release.call
      expect(runner.advance(**job)).to include(success: false, status: :stale)
      { success: true, status: :queued }
    end
    expect(report.dig(:activity, :work)).to include(status: :waiting, last_outcome: :rejected)
    prepare_for(identity: 'other-reader')
    2.times { queued }
    expect(pending.size).to eq(2)
    expect(runner.advance(**pending.last)).to include(status: :prepared)
    expect(report(user: 'other-reader')[:preparations].length).to eq(1)
    expect(report[:preparations]).to be_empty
    submit(text: 'For releases, always check upgrade first.')
    queued
    expect(runner.advance(**pending.last)).to include(status: :prepared)
    expect(report[:preparations].first[:focus]).to eq('upgrade')
  end

  it 'retries a transient dispatch refusal immediately without a worker delay' do
    prepare_for
    binding_helper.operation.call do |**job, &release|
      pending << job
      release.call
      { success: false, status: :rejected }
    end
    expect(report.dig(:activity, :work)).to include(status: :eligible, last_outcome: :rejected)
    queued
    expect(pending.size).to eq(2)
    expect(runner.advance(**pending.last)).to include(status: :prepared)
  end

  it 'does not let unrelated active traffic cancel or starve pending work for another person' do
    prepare_for
    2.times do |i|
      expect(described_class.observe_turn(identity: 'active-reader', conversation_id: 'current',
                                          exchange_id: "input-#{i}", content: 'Hello.')).to include(observed: true)
    end
    expect(queued).to include(identity: 'active-reader')
    expect(queued).to include(identity: 'active-reader')
    expect(pending.size).to eq(1)
    expect(operation).to include(kind: 'preparation', status: 'queued')
    expect(runner.advance(**pending.first, task_id: 861)).to include(success: true, status: :prepared)
    expect(operation).to include(id: pending.first[:operation_id], task_id: 861, status: 'prepared')
    expect(operation(identity: 'active-reader')).to be_nil
    expect(runner.advance(**pending.first)).to include(success: false, status: :stale)
  end

  it 'releases a refused, interrupted or blocked dispatch without losing the original preparation' do
    prepare_for
    described_class.heartbeat do |**job|
      pending << job
      { success: false, status: :rejected }
    end
    expect(operation[:status]).to eq('rejected')
    expect do
      described_class.heartbeat do |**job|
        pending << job
        raise IOError, 'dispatcher unavailable'
      end
    end.to raise_error(IOError, 'dispatcher unavailable')
    expect(operation[:status]).to eq('rejected')
    described_class.heartbeat do |**job, &release|
      pending << job
      release.call
      { success: true, status: :queued }
    end
    expect(operation[:status]).to eq('rejected')
    queued
    expect(pending.map { |job| job[:operation_id] }.uniq.size).to eq(4)
    expect(runner.advance(**pending.first)).to include(success: false, status: :stale)
    expect(runner.advance(**pending.last)).to include(success: true, status: :prepared)
    expect(operation).not_to have_key(:task_id)
  end

  it 'requires a named operation ID without admitting a supplied invalid one' do
    prepare_for
    queued
    admit = Legion::Extensions::Agentic::Executive::Helpers::GoalRoutes.context
    job = pending.fetch(0)
    expect { admit.call(**job.except(:operation_id)) }.to raise_error(ArgumentError, /operation_id/)
    expect(admit.call(**job, operation_id: nil) { raise 'invalid operation' }).to be_nil
    expect(runner.advance(**job)).to include(success: true, status: :prepared)
  end

  it 'preserves dropped work across boot and invalidates both the old binding and old job' do
    prepare_for
    heartbeat = binding_helper.operation
    admit = Legion::Extensions::Agentic::Executive::Helpers::GoalRoutes.context
    queued
    first = pending.fetch(0)
    restart
    expect(heartbeat.call).to include(error: :stale_heartbeat)
    expect(admit.call(**first) { raise 'stale operation' }).to be_nil
    queued
    expect(pending.fetch(1)[:operation_id]).not_to eq(first[:operation_id])
    expect(runner.advance(**first)).to include(success: false, status: :stale)
    expect(runner.advance(**pending.last)).to include(success: true, status: :prepared)
    expect(report[:observations]).to eq(1)
  end

  it 'keeps distinct projects pending and advances exactly one for each wake' do
    prepare_for(project: 'red')
    prepare_for(project: 'blue')
    queued
    expect(runner.advance(**pending.first)).to include(success: true, status: :prepared)
    expect([operation(project: 'red'), operation(project: 'blue')].compact.size).to eq(1)
    queued
    expect(runner.advance(**pending.last)).to include(success: true, status: :prepared)
    records = [operation(project: 'red'), operation(project: 'blue')]
    expect(records.map { |row| row[:sequence] }).to contain_exactly(1, 2)
    expect(report(project: 'red')[:preparations].size).to eq(1)
    expect(report(project: 'blue')[:preparations].size).to eq(1)
  end

  it 'does not transfer an issued operation to a later correction even after the new input drains' do
    prepare_for
    queued
    submit(text: 'For releases, always check upgrade first.')
    expect(runner.advance(**pending.first)).to include(success: false, status: :stale)
    expect(report[:preparations]).to be_empty
    queued
    expect(runner.advance(**pending.last)).to include(success: true, status: :prepared)
    expect(report[:preparations].first[:focus]).to eq('upgrade')
  end

  it 'leaves optional preparation pending on an overloaded tick and reconsiders on the next cheap tick' do
    prepare_for
    elapsed = [9, 1]
    host = described_class.registry.tick_host
    allow(host).to receive(:execute_tick).and_wrap_original do |execute, **inputs|
      execute.call(**inputs).merge(success: true, elapsed: elapsed.shift, budget: 10)
    end
    queued
    expect(pending).to be_empty
    expect(operation).to be_nil
    queued
    expect(runner.advance(**pending.fetch(0))).to include(success: true, status: :prepared)
  end
end
