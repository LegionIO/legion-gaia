# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'recovering delivered feedback' do
  include_context 'a verified GAIA partnership'

  let(:ledger) { Legion::Gaia::ResponseAttribution }
  let(:behavior) { Legion::Gaia::BehavioralSynapse }

  def deliver_habit
    Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
    rule = behavior.crystallize(identity: person, domain: 'tone', directive: 'Be direct', origin: 'explicit')
    request = described_class.observe_turn(identity: person, conversation_id: 'thread', exchange_id: 'one',
                                           content: 'Can you review this release?')
    expect(request[:observed]).to be(true)
    proposal = advice(id: 'one', thread: 'thread')
    applied = { behavioral_synapse_ids: [rule.fetch(:id)], delivery_status: :sent,
                context_key: request[:context_key], conversation_id: 'thread', exchange_id: 'one', response_id: 'wire' }
    expect(described_class.record_response_applied(identity: person, advisory_id: proposal.fetch(:advisory_id),
                                                   applied: applied)).to include(recorded: true, durable: true)
  end

  def react
    described_class.observe_turn(identity: person, conversation_id: 'thread', exchange_id: 'two',
                                 content: 'That was helpful.', in_reply_to: 'wire')
  end

  def successes
    behavior.for(identity: person, domain: 'tone').fetch(:consecutive_successes)
  end

  def grade_count
    runner = described_class.calibration_runner_for(identity: person)
    runner.calibration_stats(identity: person, agent_id: agent).fetch(:history_counts).fetch('tone_adjustment', 0)
  end

  def interrupt_after(stage:)
    allow(ledger).to receive(:checkpoint_feedback).and_wrap_original do |original, **keywords|
      raise IOError, 'interrupted after target write' if keywords[:stage] == stage

      original.call(**keywords)
    end
  end

  it 'resumes a missing required calibration exactly once without inventing new input' do
    deliver_habit
    allow(described_class).to receive(:calibration_runner_for).and_call_original
    allow(described_class).to receive(:calibration_runner_for).with(identity: person).and_return(nil)
    expect(react).to include(observed: true)
    expect(successes).to eq(0)
    expect(ledger.status_for(identity: person)).to include(completed: 0, retryable: 1)
    allow(described_class).to receive(:calibration_runner_for).with(identity: person).and_call_original
    restart
    expect(successes).to eq(1)
    expect(ledger.status_for(identity: person)).to include(completed: 1, uncertain: 0)
    expect(react).to include(observed: false, reason: :duplicate)
    restart
    expect(successes).to eq(1)
    expect(report[:observations]).to eq(2)
  end

  %w[calibration behavior].each do |stage|
    it "credits the reply once if the #{stage} write succeeds but its acknowledgement is lost" do
      deliver_habit
      interrupt_after(stage: stage)
      expect(react).to include(observed: true)
      expect(grade_count).to eq(1)
      expect(successes).to eq(stage == 'behavior' ? 1 : 0)
      expect(ledger.status_for(identity: person)).to include(retryable: 1, completed: 0)
      allow(ledger).to receive(:checkpoint_feedback).and_call_original
      2.times do
        restart
        expect(grade_count).to eq(1)
        expect(successes).to eq(1)
        expect(ledger.status_for(identity: person)).to include(completed: 1, uncertain: 0, retryable: 0)
      end
    end
  end

  it 'leaves one correction trace when its own acknowledgement is interrupted' do
    deliver_habit
    interrupt_after(stage: 'correction')
    correction = 'Use short sentences'
    result = described_class.observe_turn(identity: person, conversation_id: 'thread', exchange_id: 'two',
                                          content: 'Wrong answer', in_reply_to: 'wire',
                                          corrected_constraint: correction, domain: 'tone')
    expect(result).to include(observed: true)
    expect(ledger.status_for(identity: person)).to include(retryable: 1, completed: 0)
    allow(ledger).to receive(:checkpoint_feedback).and_call_original
    restart
    runner = described_class.registry.runner_instances_for(identity: person).fetch(:Memory_Traces)
    rows = runner.retrieve_by_domain(identity: person, agent_id: agent, domain_tag: 'correction', min_strength: 0.0)
    expect(rows[:traces].size).to eq(1)
    expect(Legion::JSON.dump(rows[:traces])).not_to include(correction)
    expect(ledger.corrections_for(identity: person, conversation_id: 'thread').first[:content_payload])
      .to include(corrected_constraint: correction)
    expect(grade_count).to eq(1)
    expect(behavior.for(identity: person, domain: 'tone')[:consecutive_failures]).to eq(1)
    expect(ledger.status_for(identity: person)).to include(completed: 1, retryable: 0)
  end

  it 'does not restore work against an erased relationship after a restart' do
    deliver_habit
    allow(described_class).to receive(:calibration_runner_for).and_call_original
    allow(described_class).to receive(:calibration_runner_for).with(identity: person).and_return(nil)
    expect(react).to include(observed: true)
    expect(described_class.erase_private_mind!(identity: person)).to include(erased: true)
    allow(described_class).to receive(:calibration_runner_for).with(identity: person).and_call_original
    restart
    expect(successes).to eq(0)
    expect(grade_count).to eq(0)
    expect(ledger.status_for(identity: person)).to include(completed: 0)
  end

  it 'resumes a scoped priority judgement after the Mind commit without creating a second choice' do
    2.times { submit(text: 'The rollback check helped.', project: 'blue') }
    submit(text: 'Can we ship?', id: 'decision', project: 'blue')
    offer = advice(id: 'decision')
    applied = { adjustment_ids: offer.fetch(:partner_directives).map { |item| item[:id] },
                conversation_id: 'c', exchange_id: 'decision', response_id: 'draft', delivery_status: :sent,
                context_key: offer.dig(:selected, :context_key) }
    expect(described_class.record_response_applied(identity: person, advisory_id: offer.fetch(:advisory_id),
                                                   applied: applied)).to include(durable: true)
    interrupt_after(stage: 'priority')
    submit(text: 'The rollback check did not help.', project: 'blue', in_reply_to: 'draft')
    expect(ledger.status_for(identity: person)).to include(completed: 0, retryable: 1)
    before = report(project: 'blue').slice(:goals, :selected_goal, :vetoes, :observations)
    expect(before).to include(selected_goal: nil, observations: 4)
    allow(ledger).to receive(:checkpoint_feedback).and_call_original
    restart
    expect(ledger.status_for(identity: person)).to include(completed: 1, retryable: 0)
    expect(report(project: 'blue').slice(*before.keys)).to eq(before)
  end

  it 'closes an interrupted completion without grading the durable synapse a second time' do
    deliver_habit
    allow(ledger).to receive(:complete_feedback).and_raise(IOError, 'interrupted before completion')
    expect(react).to include(observed: true)
    expect(successes).to eq(1)
    allow(ledger).to receive(:complete_feedback).and_call_original
    restart
    expect(successes).to eq(1)
    expect(ledger.status_for(identity: person)).to include(completed: 1, uncertain: 0)
    restart
    expect(successes).to eq(1)
  end
end
