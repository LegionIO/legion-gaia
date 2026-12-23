# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/executive/runners/goals'

RSpec.describe Legion::Gaia, 'idle goal scheduling' do
  include_context 'a verified GAIA partnership'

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
              cues: ['pottery samples'], ref: '', evidence: text }
    data = { domain: 'general', topic: 'pottery samples', cues: ['pottery samples'], relevant_ids: [],
             signals: [], preferences: [], concepts: [claim] }
    allow(Legion::LLM).to receive(:started?).and_return(true)
    expect(Legion::LLM).to receive(:structured).once.and_return(valid: true, data: data)
    submit(text: text)
    expect(report[:selected_pursuit]).to include(stage: 'plan', attempts: 0)
  end

  it 'checks the authorized work indexes once per empty heartbeat and releases the slot' do
    expect(store).to receive(:work_due?).twice.and_call_original
    expect(described_class).not_to receive(:work_policy_revision)
    expect(store).not_to receive(:prepare_next)
    2.times { described_class.heartbeat { raise 'unexpected dispatch' } }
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
