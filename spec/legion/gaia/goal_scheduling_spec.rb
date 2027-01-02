# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/executive/runners/goals'

RSpec.describe Legion::Gaia, 'idle goal scheduling' do
  include_context 'a verified GAIA partnership'
  include_context 'a deferred GAIA interpretation'

  around do |example|
    Legion::Settings.with_overlay(gaia: { absence: { enabled: false } }) { example.run }
  end

  let(:store) { described_class.instance_variable_get(:@mind_store) }
  let(:runner) { Legion::Extensions::Agentic::Executive::Runners::Goals }

  def schedule(audit: false, **)
    tick = { success: true, elapsed: 1, budget: 10, phases_scheduled: audit ? [:memory_audit] : [] }
    described_class.send(:goal_job, result: tick, signals: [])
  end

  def prepare(**)
    submit(text: 'For releases, always check rollback first.')
  end

  def propose(**)
    text = 'I need a weekly checklist for comparing the quality of pottery samples.'
    claim = { kind: 'need', action: 'assert', scope: 'standing', topic: 'pottery samples',
              value: 'Check the quality of pottery samples each week.', source: 'explicit', confidence: 1.0,
              cues: ['pottery samples'], ref: '', evidence: text,
              evidence_requirement: { source_phrase: '', coverage: 'none', references: [], evidence: '' },
              review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
    data = { domain: 'general', topic: 'pottery samples', cues: ['pottery samples'], relevant_ids: [],
             signals: [], preferences: [], concepts: [claim],
             direction: { check: '', countercheck: '', evidence: '', ref: '' } }
    allow(Legion::LLM).to receive(:started?).and_return(true)
    expect(Legion::LLM).to receive(:chat).once.and_return(narration(text: Legion::JSON.dump(data)))
    submit(text: text)
    expect(report[:selected_pursuit]).to include(stage: 'plan', attempts: 0)
  end

  it 'checks the authorized work indexes once per empty heartbeat and releases the slot' do
    expect(store).to receive(:work_due?).twice.and_call_original
    expect(described_class).not_to receive(:work_policy_revision)
    expect(store).not_to receive(:prepare_next)
    2.times { described_class.heartbeat { raise 'unexpected dispatch' } }
  end

  it 'binds tool access to the work owner, operation, live permission and exact lease' do
    server = Object.new
    approvals = []
    provider = lambda do |worker_id:, operation_id:, names:, authorized_owner:, **|
      expect(db.in_transaction?).to be(false)
      expect(worker_id).to eq(agent)
      expect(authorized_owner.call(identity: 'another-reader')).to be(false)
      expect(authorized_owner.call(identity: person)).to be(true)
      approvals << [operation_id, names, authorized_owner]
      server
    end
    described_class.shutdown
    described_class.boot(agent_id: agent, research: provider)
    propose
    job = schedule
    names = Legion::Extensions::Agentic::Executive::GoalManagement::Research.available_tools.first(1)
    operation_id = job.fetch(:operation_id)
    host = Legion::Extensions::Agentic::Executive::Helpers::GoalRoutes.context
    stale = nil
    host.call(**job) do |mind:, operation:, owner:, ready:, research:, **|
      claim = mind.reserve_work(operation: operation) { |id| owner.call(owner: id) }
      current = -> { ready.call && mind.current_work?(claim: claim) }
      request = { current: current, operation_id: operation_id, names: names }
      expect(research.call(**request, names: names + ['unlisted'])).to be_nil
      expect(research.call(**request, operation_id: 'another-operation')).to be_nil
      expect(research.call(**request, current: -> { false })).to be_nil
      paused = { executive: { goal_management: { research: { enabled: false } } } }
      Legion::Settings.with_overlay(extensions: { agentic: paused }) do
        expect(research.call(**request)).to be_nil
      end
      expect(research.call(**request)).to equal(server)
      stale = -> { research.call(**request) }
      { initiative: { status: :stale } }
    end
    expect(approvals.size).to eq(1)
    expect(approvals.first.first(2)).to eq([operation_id, names])
    expect(approvals.first.last.call(identity: person)).to be(false)
    expect(stale.call).to be_nil
    restart
    expect(stale.call).to be_nil
    expect(approvals.size).to eq(1)
  end

  it 'never accepts a tool capability from the queued payload or a previous host' do
    propose
    provider = ->(**) { raise 'untrusted provider used' }
    host = Legion::Extensions::Agentic::Executive::Helpers::GoalRoutes.context
    job = schedule
    host.call(**job, research: provider) do |**context|
      expect(context).not_to have_key(:research)
      { initiative: { status: :stale } }
    end
    restart
    expect(host.call(**job) { raise 'expired boot' }).to be_nil
  end

  it 'uses one fresh policy for the empty tick and another for the queue on each warm heartbeat' do
    policy = Legion::Extensions::Extinction::Containment
    allow(Legion::LLM).to receive(:started?).and_return(true)
    described_class.heartbeat { raise 'unexpected dispatch' }
    allow(policy).to receive(:status).and_call_original
    allow(policy).to receive(:allowed_all?).and_call_original
    2.times { described_class.heartbeat { raise 'unexpected dispatch' } }

    expect(policy).to have_received(:status).exactly(4).times
    expect(policy).to have_received(:allowed_all?).with(agent_id: agent, capabilities: %i[read learn]).twice
    expect(policy).to have_received(:allowed_all?).with(agent_id: agent, capabilities: %i[read learn pursue]).twice
  end

  it 'checks only pending work during an audit and keeps local preparation available' do
    prepare
    expect(store).to receive(:work_due?).with(prepare_only: true).once.and_call_original
    expect(described_class).not_to receive(:work_policy_revision)
    job = schedule(audit: true)
    expect(job).to include(prepare_only: true)
    expect(runner.advance(**job)).to include(success: true, status: :prepared)
  end

  it 'leaves a due initiative untouched on an audit or without reasoning and selects it once on resumption' do
    propose
    expect(store).to receive(:work_due?).with(prepare_only: true).once.ordered.and_call_original
    expect(store).to receive(:work_due?).with(prepare_only: false).once.ordered.and_call_original
    expect(described_class).to receive(:work_policy_revision).once.ordered.and_call_original
    expect(store).to receive(:work_due?).with(prepare_only: false).once.ordered.and_call_original
    expect(described_class).to receive(:work_policy_revision).once.ordered.and_call_original
    expect(schedule(audit: true)).to be_nil
    Legion::Settings.with_overlay(extensions: { extinction: { blocked_at: { reason: 0 } } }) do
      expect(schedule).to be_nil
    end
    expect(schedule).to include(prepare_only: false)
    expect(schedule).to be_nil
    expect(report[:selected_pursuit]).to include(stage: 'plan', attempts: 0)
  end

  it 'denies access before the index probe and rechecks permission on pickup' do
    prepare
    allow(store).to receive(:work_due?).and_call_original
    policy = { extensions: { extinction: { blocked_at: { pursue: 0 } } } }
    Legion::Settings.with_overlay(policy) { expect(schedule).to be_nil }
    expect(store).not_to have_received(:work_due?)

    job = schedule
    expect(job).to include(prepare_only: true)
    Legion::Settings.with_overlay(policy) { expect(runner.advance(**job)).to include(success: false, status: :stale) }
    expect(report[:preparations]).to be_empty
    expect(runner.advance(**schedule)).to include(success: true, status: :prepared)
  end

  it 'leaves pending work untouched if permission changes after the index probe and before the queue write' do
    prepare
    original_contexts = store.read(identity: person).fetch(:contexts)
    allow(store).to receive(:work_due?).and_call_original
    allow(store).to receive(:prepare_next).and_wrap_original do |original, **options, &reserve|
      original.call(**options) do |state|
        Legion::Settings.with_overlay(extensions: { extinction: { blocked_at: { pursue: 0 } } }) { reserve.call(state) }
      end
    end

    expect(schedule).to be_nil
    expect(store).to have_received(:work_due?).once.ordered
    expect(store).to have_received(:prepare_next).once.ordered
    expect(store.read(identity: person).fetch(:contexts)).to eq(original_contexts)

    allow(store).to receive(:prepare_next).and_call_original
    expect(runner.advance(**schedule)).to include(success: true, status: :prepared)
    expect(report[:preparations].size).to eq(1)
  end

  it 'releases the handoff after an interrupted probe without claiming the pending item' do
    prepare
    allow(store).to receive(:work_due?).and_raise(IOError, 'interrupted read')
    expect { schedule }.to raise_error(IOError, 'interrupted read')
    allow(store).to receive(:work_due?).and_call_original
    expect(runner.advance(**schedule)).to include(success: true, status: :prepared)
    expect(report[:preparations].size).to eq(1)
  end
end
