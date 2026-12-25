# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/learning/turn_jobs'

RSpec.describe Legion::Gaia, 'recovering delivered feedback' do
  include_context 'a verified GAIA partnership'

  let(:ledger) { Legion::Gaia::ResponseAttribution }
  let(:behavior) { Legion::Gaia::BehavioralSynapse }

  def deliver_habit(id: 'one', wire: 'wire')
    Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
    rule = behavior.for(identity: person, domain: 'tone') ||
           behavior.crystallize(identity: person, domain: 'tone', directive: 'Be direct', origin: 'explicit')
    request = described_class.observe_turn(identity: person, conversation_id: 'thread', exchange_id: id,
                                           content: 'Can you review this release?')
    expect(request[:observed]).to be(true)
    proposal = advice(id: id, thread: 'thread')
    applied = { behavioral_synapse_ids: [rule.fetch(:id)], delivery_status: :sent,
                context_key: request[:context_key], conversation_id: 'thread', exchange_id: id, response_id: wire }
    expect(described_class.record_response_applied(identity: person, advisory_id: proposal.fetch(:advisory_id),
                                                   applied: applied)).to include(recorded: true, durable: true)
  end

  def react(id: 'two', reply: 'wire')
    described_class.observe_turn(identity: person, conversation_id: 'thread', exchange_id: id,
                                 content: 'That was helpful.', in_reply_to: reply)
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

  %i[explicit superseded inferred].each do |kind|
    it "checks learning and replay across restarts for a linked rejection (#{kind} priority)" do
      if kind == :explicit
        submit(text: 'For releases, always check rollback first.')
      else
        2.times { submit(text: 'The rollback check helped.') }
      end
      submit(text: 'Can we ship?', id: 'question')
      proposal = advice(id: 'question')
      priority = proposal.dig(:selected, :adjustments).find { |item| item[:field] == 'partner_priority' }
      expect(priority[:focus]).to eq('rollback')
      applied = { conversation_id: 'c', exchange_id: 'question', response_id: 'answer', delivery_status: :returned,
                  context_key: proposal.dig(:selected, :context_key), adjustment_ids: [priority[:adjustment_id]] }
      expect(described_class.record_response_applied(identity: person, advisory_id: proposal[:advisory_id],
                                                     applied: applied)).to include(durable: true)
      submit(text: 'For releases, always check upgrade first.') if kind == :superseded
      restart

      reaction = { identity: person, conversation_id: 'c', exchange_id: 'feedback', in_reply_to: 'answer',
                   content: 'The rollback check did not help.' }
      expected = kind == :inferred ? [:feedback] : []
      expect(described_class.observe_turn(**reaction)).to include(observed: true, learned: expected.any?,
                                                                  evidence_changes: expected)
      restart
      expect(ledger.status_for(identity: person)).to include(completed: 1, retryable: 0, pending: 0)
      expect(described_class.observe_turn(**reaction)).to include(observed: false, learned: false, reason: :duplicate)
      submit(text: 'Can we ship?', id: 'repeat')
      priorities = Array(advice(id: 'repeat').dig(:selected, :adjustments)).filter_map do |item|
        item[:focus] if item[:field] == 'partner_priority'
      end
      expect(priorities).to eq({ explicit: ['rollback'], superseded: ['upgrade'], inferred: [] }.fetch(kind))
    end
  end

  context 'when hosted by the learning job engine' do
    let(:scheduler) { Legion::Extensions::Agentic::Learning::TurnJobs }
    let(:jobs) { [] }
    let(:admission) { { success: true, status: :queued } }
    let(:principal) { Object.new }

    before do
      deliver_habit
      allow(described_class).to receive(:learning_hosted?).and_return(true)
      allow(described_class).to receive(:learning_job_available?).and_return(true)
      allow(described_class).to receive(:scheduled_principal).and_return(principal)
      allow(scheduler).to receive(:submit) do |**job|
        jobs << job
        admission.dup
      end
    end

    after { jobs.each { |job| job.fetch(:cleanup).call } }

    def recover
      described_class.send(:recover_feedback, identity: person)
    end

    it 'journals before scheduling and coalesces recovery until the admitted worker runs' do
      expect(react).to include(observed: true)
      expect(ledger).not_to be_dirty
      expect(ledger.status_for(identity: person)).to include(retryable: 1, completed: 0)
      expect(react).to include(observed: false, reason: :duplicate)
      2.times { recover }
      expect(jobs.size).to eq(1)
      expect(jobs.first.keys).to contain_exactly(:principal, :operation, :cleanup)
      expect(jobs.first[:principal]).to equal(principal)
      expect(grade_count).to eq(0)
      expect(successes).to eq(0)
      run = jobs.first.fetch(:operation)
      expect(run.call).to eq(success: true, status: :learned)
      expect(run.call).to eq(success: false, status: :stale)
      recover
      expect(jobs.size).to eq(1)
      expect(grade_count).to eq(1)
      expect(successes).to eq(1)
      expect(ledger.status_for(identity: person)).to include(retryable: 0, completed: 1)
    end

    it 'leaves an unavailable or rejected submission pending without falling back to direct grading' do
      allow(described_class).to receive(:learning_job_available?).and_return(false)
      expect(react).to include(observed: true)
      expect(jobs).to be_empty
      allow(described_class).to receive(:learning_job_available?).and_return(true)
      admission.replace(success: false, status: :rejected)
      recover
      expect(jobs.size).to eq(1)
      expect(ledger.status_for(identity: person)).to include(retryable: 1)
      expect(grade_count).to eq(0)
      expect(successes).to eq(0)

      admission.replace(success: true, status: :queued)
      recover
      expect(jobs.size).to eq(2)
      expect(jobs.first[:operation].call).to eq(success: false, status: :stale)
      expect(jobs.last[:operation].call).to eq(success: true, status: :learned)
      expect(successes).to eq(1)
    end

    it 'drains a second verified claim admitted during grading in the same worker' do
      deliver_habit(id: 'other', wire: 'other-wire')
      expect(react).to include(observed: true)
      added = false
      allow(described_class).to receive(:feedback_effect).and_wrap_original do |method, **args|
        unless added
          added = true
          expect(react(id: 'another', reply: 'other-wire')).to include(observed: true)
        end
        method.call(**args)
      end
      expect(jobs.fetch(0)[:operation].call).to eq(success: true, status: :learned)
      expect(jobs.size).to eq(1)
      expect(grade_count).to eq(2)
      expect(successes).to eq(2)
      expect(ledger.status_for(identity: person)).to include(retryable: 0, completed: 2)
    end

    it 'releases an expired handoff without letting late cleanup discard its replacement' do
      react
      expired = jobs.fetch(0)
      expired.fetch(:cleanup).call
      recover
      expired.fetch(:cleanup).call
      recover
      expect(jobs.size).to eq(2)
      expect(expired[:operation].call).to eq(success: false, status: :stale)
      expect(jobs.last[:operation].call).to eq(success: true, status: :learned)
      expect(grade_count).to eq(1)
    end

    it 'resumes a durable plan on a fresh boot and refuses the previous worker' do
      react
      previous = jobs.fetch(0)
      restart
      expect(jobs.size).to eq(2)
      expect(previous[:operation].call).to eq(success: false, status: :stale)
      expect(grade_count).to eq(0)
      expect(jobs.last[:operation].call).to eq(success: true, status: :learned)
      expect(grade_count).to eq(1)
      expect(successes).to eq(1)
    end

    it 'recovers an acknowledged destination without grading it a second time' do
      interrupt_after(stage: 'calibration')
      react
      expect(jobs.fetch(0)[:operation].call).to eq(success: false, status: :failed)
      expect(grade_count).to eq(1)
      expect(successes).to eq(0)
      allow(ledger).to receive(:checkpoint_feedback).and_call_original
      recover
      expect(jobs.fetch(1)[:operation].call).to eq(success: true, status: :learned)
      expect(grade_count).to eq(1)
      expect(successes).to eq(1)
    end

    it 'finishes a replayed final effect without reporting another learning event' do
      interrupt_after(stage: 'behavior')
      react
      expect(jobs.fetch(0)[:operation].call).to eq(success: false, status: :failed)
      expect(successes).to eq(1)
      allow(ledger).to receive(:checkpoint_feedback).and_call_original
      restart
      expect(jobs.fetch(1)[:operation].call).to eq(success: true, status: :interpreted)
      expect(ledger.status_for(identity: person)).to include(completed: 1, retryable: 0)
      expect(grade_count).to eq(1)
      expect(successes).to eq(1)
    end

    it 'does not apply a queued plan after erasure' do
      react
      expect(described_class.erase_private_mind!(identity: person)).to include(erased: true)
      expect(jobs.fetch(0)[:operation].call).to eq(success: false, status: :stale)
      expect(grade_count).to eq(0)
      expect(successes).to eq(0)
    end
  end

  it 'admits only one worker for an active plan and refuses its stale copy after completion' do
    deliver_habit
    copied = nil
    allow(described_class).to receive(:feedback_effect).and_wrap_original do |method, **args|
      if args[:stage] == 'calibration' && copied.nil?
        copied = ledger.pending_feedback(identity: person).fetch(0)
        competitor = Thread.new { described_class.send(:apply_claimed_feedback, receipt: copied, store: args[:store]) }
        expect(competitor.join(2)&.value).to include(graded: false, reason: :feedback_pending)
      end
      method.call(**args)
    end

    expect(react).to include(observed: true)
    expect(copied).not_to be_nil
    expect(described_class.send(:apply_claimed_feedback, receipt: copied, store: Legion::Apollo::Local))
      .to include(graded: false, reason: :feedback_pending)
    expect(grade_count).to eq(1)
    expect(successes).to eq(1)
    expect(ledger.status_for(identity: person)).to include(completed: 1, retryable: 0)
  end

  it 'keeps the original failure before admission and releases a failed owner for retry' do
    apply = ->(receipt) { described_class.send(:apply_claimed_feedback, receipt: receipt, store: nil) }
    expect { apply.call({}) }.to raise_error(KeyError, /effects/)
    expect { apply.call({ effects: {} }) }.to raise_error(KeyError, /id/)

    receipt = { effects: { id: 'retry-after-provider-error' } }
    allow(described_class).to receive(:feedback_current?).and_raise(IOError, 'read interrupted')
    expect { apply.call(receipt) }.to raise_error(IOError, 'read interrupted')
    allow(described_class).to receive(:feedback_current?).and_return(false)
    expect(apply.call(receipt)).to eq(graded: false, reason: :stale_feedback)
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
