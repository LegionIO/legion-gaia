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
