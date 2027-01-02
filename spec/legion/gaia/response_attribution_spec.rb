# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::ResponseAttribution do
  let(:store) do
    Class.new do
      attr_accessor :fail_writes
      attr_reader :rows

      def initialize(**)
        @rows = {}
      end

      def write_entry(**entry)
        return { success: false } if fail_writes

        @rows[entry[:tags].sort] = entry.merge(id: @rows.size + 1)
        { success: true }
      end

      def gaia_entries(tags:, **)
        matches = @rows.values.select { |row| (tags - row[:tags]).empty? }
        { success: true, results: matches }
      end
    end.new
  end

  before do
    described_class.reset!
    Legion::Gaia::BondRegistry.reset!
    Legion::Gaia::BehavioralSynapse.reset!
  end

  after do
    described_class.reset!
    Legion::Gaia::BondRegistry.reset!
    Legion::Gaia::BehavioralSynapse.reset!
  end

  def propose(advisory_id: 'a1', identity: 'alice', conversation_id: 'c1', exchange_id: 'e1', **)
    described_class.register_advisory(
      advisory_id: advisory_id, identity: identity, conversation_id: conversation_id, exchange_id: exchange_id,
      selected: { behavioral_synapse_ids: ["#{identity}-brief", "#{identity}-tone"], trace_ids: ['t1'],
                  adjustment_ids: ["#{advisory_id}:system_prompt"],
                  sources: [{ source_id: "#{identity}-brief", type: :synapse, domain: 'brevity' }] }
    )
  end

  def deliver(advisory_id: 'a1', identity: 'alice', **applied)
    delivery = { behavioral_synapse_ids: ["#{identity}-brief"], delivery_status: :returned }.merge(applied)
    described_class.record_applied(advisory_id: advisory_id, identity: identity, store: store, applied: delivery)
  end

  def feedback(identity: 'alice', **observation)
    described_class.claim_feedback(identity: identity, store: store,
                                   observation: { feedback_id: 'f1', advisory_id: 'a1' }.merge(observation))
  end

  def with_attribution(**policy, &)
    Legion::Settings.with_overlay(gaia: { learning: { attribution: policy } }, &)
  end

  def deliver_prompt(id:)
    adjustment = { adjustment_id: 'line', kind: 'onboarding', source: 'mind', field: 'context', scope: 'global' }
    described_class.register_advisory(identity: 'alice', advisory_id: id, conversation_id: 'c1', exchange_id: id,
                                      selected: { adjustment_ids: ['line'], adjustments: [adjustment] })
    expect(deliver(advisory_id: id, behavioral_synapse_ids: [], response_id: "reply-#{id}",
                   adjustment_ids: ['line'], visible_adjustment_ids: ['line'])).to include(durable: true)
  end

  context 'when interpretation finishes after an onboarding proposal' do
    include_context 'a verified GAIA partnership'
    include_context 'a deferred GAIA interpretation'

    let(:gaia) { Legion::Gaia }
    let(:jobs) { [] }
    let(:scope) { { identity: person, conversation_id: 'thread', exchange_id: 'first' } }
    let(:example) do
      path = File.expand_path('../../../examples/conversations/rehearsal.json', __dir__)
      Legion::JSON.load(File.read(path)).fetch(:turns).fetch(:pattern)
    end

    before do
      install_worker_principal
      scheduler = Legion::Extensions::Agentic::Learning::TurnJobs
      allow(scheduler).to receive(:hosted?).and_return(true)
      allow(scheduler).to receive(:available?).and_return(true)
      allow(scheduler).to receive(:submit) do |operation:, **|
        jobs << operation
        { success: true, status: :queued }
      end
      allow(Legion::LLM).to receive(:started?).and_return(true)
      allow(Legion::LLM).to receive(:chat) do |messages:, **|
        candidates = Legion::JSON.load(messages.first.fetch(:content))[:candidates]
        unless candidates
          turn = example.fetch(:interpretation).merge(direction: { check: '', countercheck: '', evidence: '', ref: '' })
          next narration(text: Legion::JSON.dump(turn))
        end

        checks = candidates.map do |item|
          evidence = example[:checks].find do |check|
            check.values_at(:group, :proposal) == item.values_at(:group, :proposal)
          end
          { ref: item[:ref], supported: evidence&.fetch(:supported, false) == true }
        end
        narration(text: Legion::JSON.dump(checks: checks))
      end
    end

    def prepare_notice
      event = gaia.observe_turn(**scope, content: example[:human], event_key: 'e' * 64)
      expect(event).to include(observed: true, interpretation_status: :queued)
      caller = { requested_by: { type: :human, principal_id: person } }
      offer = gaia.advise(caller: caller, conversation_id: 'thread', exchange_id: 'first',
                          context_key: event.fetch(:context_key))
      notice = offer.fetch(:partner_context_items).find { |row| row[:kind] == 'onboarding' }
      ref = scope.merge(advisory_id: offer.fetch(:advisory_id), context_key: event[:context_key])
      applied = ref.except(:identity, :advisory_id).merge(response_id: 'wire', delivery_status: :sent,
                                                          adjustment_ids: [notice.fetch(:id)],
                                                          visible_adjustment_ids: [notice.fetch(:id)])
      expect(gaia.advisory_current?(**ref)).to be(true)
      [ref, applied]
    end

    it 'credits only the unchanged first notice after its own interpretation' do
      ref, applied = prepare_notice
      issuer = ref.slice(:identity, :advisory_id)
      prior = described_class.selection_for(**issuer).fetch(:revision)
      expect(jobs.fetch(0).call).to eq(success: true, status: :learned)
      rebuilt = Legion::Gaia::Advisory.build_advisory(**scope, context_key: ref[:context_key], revision_only: true)
      expect(rebuilt).not_to eq(prior)
      expect(gaia.advisory_current?(**ref)).to be(true)
      ref.each_key { |key| expect(gaia.advisory_current?(**ref, key => 'different')).to be(false) }
      expect(gaia.advisory_current?(**ref, agent_id: 'other')).to be(false)
      Legion::Settings.with_overlay(gaia: { learning: { show_milestones: false } }) do
        expect(gaia.advisory_current?(**ref)).to be(false)
      end
      expect(gaia.record_response_applied(**issuer, applied: applied.except(:visible_adjustment_ids)))
        .to include(recorded: false)
      expect(gaia.record_response_applied(**issuer, applied: applied)).to include(recorded: true, durable: true)
      expect(gaia.record_response_applied(**issuer, applied: applied)).to include(recorded: false)
      expect(gaia.response_conversation(identity: person, response_id: 'wire')).to eq('thread')
      expect(report[:observations]).to eq(1)
    end

    it 'requires the full revision when the same proposal carried a behavioral instruction' do
      Legion::Gaia::BondRegistry.register(identity: person, bond: :partner, strength: 0.9)
      Legion::Gaia::BehavioralSynapse.crystallize(identity: person, domain: 'tone', directive: 'Be direct',
                                                  origin: 'explicit')
      ref, applied = prepare_notice
      expect(jobs.fetch(0).call).to eq(success: true, status: :learned)
      expect(gaia.advisory_current?(**ref)).to be(false)
      expect(gaia.record_response_applied(identity: person, advisory_id: ref[:advisory_id], applied: applied))
        .to include(recorded: false, reason: :stale_prompt)
      expect(gaia.response_conversation(identity: person, response_id: 'wire')).to be_nil
    end

    it 'does not extend a changed selection before interpretation or after a newer input' do
      ref, = prepare_notice
      allow(Legion::Gaia::Advisory).to receive(:build_advisory).and_return('b' * 64)
      expect(gaia.advisory_current?(**ref)).to be(false)
      allow(Legion::Gaia::Advisory).to receive(:build_advisory).and_call_original
      expect(jobs.fetch(0).call).to eq(success: true, status: :learned)
      allow(Legion::LLM).to receive(:started?).and_return(false)
      expect(gaia.observe_turn(**scope, exchange_id: 'later', content: 'Another question.')).to include(observed: true)
      expect(gaia.advisory_current?(**ref)).to be(false)
    end
  end

  it 'keeps a newer exposure queued while one worker acknowledges a copied receipt' do
    release = worker = nil
    entered = Queue.new
    release = Queue.new
    deliver_prompt(id: 'first')
    worker = Thread.new do
      described_class.apply_exposures(identity: 'alice') do |_, row|
        entered << row[:advisory_id]
        raise 'exposure timeout' unless release.pop(timeout: 5)
      end
    end
    expect(entered.pop(timeout: 2)).to eq('first')
    expect(described_class.from_apollo(store: store)).to be(true)
    described_class.apply_exposures(identity: 'alice') { raise 'duplicate exposure' }
    deliver_prompt(id: 'next')
    release << true
    expect(worker.join(2)).to equal(worker)
    expect(described_class.exposure_pending?(identity: 'alice')).to be(true)
    seen = []
    described_class.apply_exposures(identity: 'alice') { |_, row| seen << row[:advisory_id] }
    expect(seen).to eq(['next'])
    expect(described_class.exposure_pending?(identity: 'alice')).to be(false)
  ensure
    release << true if release
    worker&.join(2)
  end

  it 'retries only unacknowledged exposures after an interrupted batch and drops stale work on erasure' do
    %w[first second third].each { |id| deliver_prompt(id: id) }
    seen = []
    expect do
      described_class.apply_exposures do |_, row|
        seen << row[:advisory_id]
        raise IOError, 'interrupted' if row[:advisory_id] == 'second'
      end
    end.to raise_error(IOError, 'interrupted')
    described_class.apply_exposures { false }
    described_class.apply_exposures do |owner, row|
      seen << row[:advisory_id]
      described_class.erase_partner!(identity: owner, store: store)
    end
    expect(seen).to eq(%w[first second second])
    expect(described_class.exposure_pending?).to be(false)
  end

  it 'reserves a feedback ID and delivery during planning without persisting a partial claim' do
    propose
    deliver
    propose(advisory_id: 'a2', exchange_id: 'e2')
    deliver(advisory_id: 'a2')
    claim = described_class.claim_feedback(identity: 'alice', observation: { advisory_id: 'a1', feedback_id: 'f1' },
                                           store: store) do
      expect(feedback(feedback_id: 'f2')).to include(claimed: false, reason: :uncertain)
      expect(feedback(advisory_id: 'a2')).to include(claimed: false, reason: :duplicate_feedback)
      snapshot = Legion::JSON.load(described_class.to_apollo_entries.fetch(0).fetch(:content))
      expect(snapshot[:receipts].values).to all(include(status: 'pending'))
      expect(described_class.erase_partner!(identity: 'alice', store: store)).to include(erased: true)
      raise 'unexpected queued claim' if described_class.pending_feedback.any?
    end
    expect(claim).to include(claimed: false)
    expect(described_class.status_for(identity: 'alice')).to include(erased: true, pending: 0)
  end

  it 'releases a failed plan so the still-pending receipt can be claimed again' do
    propose
    deliver
    observation = { advisory_id: 'a1', feedback_id: 'f1' }
    expect do
      described_class.claim_feedback(identity: 'alice', store: store, observation: observation) do
        raise ArgumentError, 'failed plan'
      end
    end.to raise_error(ArgumentError, 'failed plan')
    expect(feedback).to include(claimed: true)
  end

  it 'retains the admission order when the second plan finishes first' do
    propose
    deliver
    propose(advisory_id: 'a2', exchange_id: 'e2')
    deliver(advisory_id: 'a2')
    first = { advisory_id: 'a1', feedback_id: 'f1' }
    second = { advisory_id: 'a2', feedback_id: 'f2' }
    plan = { generation: 'a' * 64, exchange: 'answered', feedback: 'neutral', types: [], remaining: [] }
    later = nil
    earlier = described_class.claim_feedback(identity: 'alice', store: store, observation: first) do |_, sequence|
      later = described_class.claim_feedback(identity: 'alice', store: store, observation: second) do |_, number|
        plan.merge(sequence: number, id: 'b' * 64)
      end
      expect(described_class.feedback_ready?(receipt: later.fetch(:receipt))).to be(false)
      plan.merge(sequence: sequence, id: 'c' * 64)
    end
    expect(described_class.feedback_ready?(receipt: earlier.fetch(:receipt))).to be(true)
    described_class.reset!
    expect(described_class.from_apollo(store: store)).to be(true)
    pending = described_class.pending_feedback(identity: 'alice')
    expect(pending.map { |row| row[:advisory_id] }).to eq(%w[a1 a2])
    expect(described_class.feedback_ready?(receipt: pending.last)).to be(false)
    expect(described_class.complete_feedback(identity: 'alice', store: store, **first)).to include(completed: true)
    expect(described_class.feedback_ready?(receipt: pending.last)).to be(true)
  end

  it 'keeps erasure retryable while an older feedback write is still in flight' do
    release = worker = nil
    entered = Queue.new
    release = Queue.new
    propose
    deliver
    allow(store).to receive(:write_entry).and_wrap_original do |method, **entry|
      if entry[:tags].include?('response-attribution') && !Legion::JSON.load(entry[:content])[:erased]
        entered << true
        raise 'claim timeout' unless release.pop(timeout: 5)
      end
      method.call(**entry)
    end
    worker = Thread.new { feedback(explicit_feedback: :negative) }
    expect(entered.pop(timeout: 2)).to be(true)
    expect(feedback(feedback_id: 'different')).to include(claimed: false, reason: :uncertain)
    bonds = Legion::Gaia::BondRegistry
    expect(bonds.persist_lifecycle(identity: 'alice', state: :terminating, store: store)).to be(true)
    expect(described_class.erase_partner!(identity: 'alice', store: store)).to include(erased: false, durable: false)
    release << true
    expect(worker.join(2)&.value).to include(claimed: false)
    expect(described_class).to be_dirty
    expect(described_class.erase_partner!(identity: 'alice', store: store)).to include(erased: true)
    described_class.reset!
    bonds.reset!
    expect(bonds.hydrate_lifecycle(store: store)).to be(true)
    expect(described_class.from_apollo(store: store)).to be(true)
    expect(propose).to include(registered: false, reason: :identity_blocked)
    expect(described_class.status_for(identity: 'alice')).to include(erased: true, pending: 0, uncertain: 0)
  ensure
    release << true if release
    worker&.join(2)
  end

  it 'does not acknowledge an owner write after erasure wins during the storage reply' do
    propose
    allow(Legion::Gaia::TrackerPersistence).to receive(:write_entry).and_wrap_original do |method, **args, &current|
      written = method.call(**args, &current)
      unless Legion::JSON.load(args.dig(:entry, :content))[:erased]
        expect(described_class.erase_partner!(identity: 'alice', store: store)).to include(durable: true)
        expect(current.call).to be(false)
      end
      written
    end
    expect(deliver).to include(recorded: false, durable: false)
    described_class.reset!
    expect(described_class.from_apollo(store: store)).to be(true)
    expect(propose).to include(reason: :identity_erased)
  end

  it 'honors an older erasure on late hydration without rolling back the live revision' do
    prior = store.class.new
    expect(described_class.erase_partner!(identity: 'alice', store: prior)).to include(durable: true)
    described_class.reset!
    deliver_prompt(id: 'first')
    deliver_prompt(id: 'second')
    live = Legion::JSON.load(store.rows.values.first.fetch(:content))

    expect(described_class.from_apollo(store: prior)).to be(true)
    expect(described_class.exposure_pending?).to be(false)
    expect(described_class).to be_dirty
    expect(Legion::Gaia::TrackerPersistence.flush_tracker(tracker: described_class, store: prior)).to be(true)
    described_class.reset!
    expect(described_class.from_apollo(store: prior)).to be(true)
    restored = Legion::JSON.load(described_class.to_apollo_entries.fetch(0).fetch(:content))
    expect(restored).to include(revision: live[:revision], erased: true, receipts: {}, tombstones: [])
    expect(propose).to include(registered: false, reason: :identity_erased)
  end

  it 'keeps failed writes dirty while a different owner persists an acknowledged delivery' do
    propose
    store.fail_writes = true
    expect(deliver).to include(durable: false)
    store.fail_writes = false
    propose(identity: 'bob')
    expect(deliver(identity: 'bob')).to include(durable: true)
    expect(described_class).to be_dirty
    expect(Legion::Gaia::TrackerPersistence.flush_tracker(tracker: described_class, store: store)).to be(true)
    expect(described_class).not_to be_dirty
  end

  it 'does not grade a proposal, missing applied IDs, or IDs not selected for this human' do
    propose
    expect(feedback).to include(claimed: false, reason: :unmatched)
    expect(deliver(behavioral_synapse_ids: [])).to include(recorded: false, reason: :missing_applied_ids)
    expect(deliver(behavioral_synapse_ids: ['bob-brief'])).to include(recorded: false, reason: :unselected_ids)
    expect(deliver(identity: 'bob')).to include(recorded: false, reason: :unknown_advisory)
  end

  it 'retains only explicitly applied IDs instead of expanding to every selected source' do
    propose
    recorded = deliver
    expect(recorded).to include(recorded: true, durable: true)
    expect(recorded[:receipt]).to include(behavioral_synapse_ids: ['alice-brief'], trace_ids: [], domain: 'brevity')
    expect(feedback[:receipt][:behavioral_synapse_ids]).to eq(['alice-brief'])
  end

  it 'refuses generated, interrupted, or unspecified delivery outcomes' do
    propose
    %i[generated interrupted].each do |outcome|
      expect(deliver(delivery_status: outcome)).to include(recorded: false, reason: :not_delivered)
    end
    expect(deliver(delivery_status: nil)).to include(recorded: false, reason: :not_delivered)
    expect(described_class.status_for(identity: 'alice')[:pending]).to eq(0)
  end

  it 'rejects an applied receipt that changes the proposal conversation' do
    propose
    expect(deliver(conversation_id: 'someone-elses-conversation')).to include(recorded: false,
                                                                              reason: :correlation_mismatch)
  end

  it 'checks supplied owner, agent, advisory, project, exchange and delivery assertions before consuming a proposal' do
    propose
    [{ identity: 'other' }, { agent_id: 'other-agent' }, { advisory_id: 'elsewhere' },
     { context_key: 'other-project' }, { exchange_id: 'other-turn' }].each do |changed|
      receipt = { behavioral_synapse_ids: ['alice-brief'], delivery_status: 'sent' }.merge(changed)
      expect(described_class.record_applied(advisory_id: 'a1', identity: 'alice', applied: receipt, store: store))
        .to include(recorded: false, reason: :correlation_mismatch)
    end
    expect(deliver(delivered: false)).to include(recorded: false, reason: :not_delivered)
    expect(deliver(outcome: 'failed')).to include(recorded: false, reason: :not_delivered)
    expect(feedback).to include(claimed: false)
    expect(store.rows).to be_empty
    expect(deliver).to include(recorded: true, durable: true)
  end

  it 'links a correction only to the applied source kind when a trace and a synapse share an ID' do
    selected = { context_key: 'global', behavioral_synapse_ids: ['same'], trace_ids: ['same'],
                 sources: [{ source_id: 'same', type: :synapse, domain: 'brevity' },
                           { source_id: 'same', type: :trace, domain: 'tone' }] }
    described_class.register_advisory(advisory_id: 'a1', identity: 'alice', conversation_id: 'c1',
                                      exchange_id: 'e1', selected: selected)
    receipt = deliver(response_id: 'r1', behavioral_synapse_ids: [], trace_ids: ['same']).fetch(:receipt)
    expect(receipt[:domains]).to eq(['tone'])
    expect(receipt[:selected][:sources]).to contain_exactly(hash_including(type: :trace))
    expect(feedback(in_reply_to: 'r1', explicit_feedback: :negative)).to include(claimed: true)
    correction = described_class.corrections_for(identity: 'alice', conversation_id: 'c1').first
    expect(correction[:content_payload]).to include(advisory_id: 'a1', exchange_id: 'e1', response_id: 'r1',
                                                    applied_trace_ids: ['same'], applied_synapse_ids: [])
    rule = { id: 'same', identity: 'alice', domain: 'brevity', status: 'active', confidence: 0.9,
             directive: 'Be brief', origin: 'explicit' }
    model = Legion::Gaia::PartnerModel.build(identity: 'alice', conversation_id: 'c1',
                                             synapses: [rule], preferences: [])
    expect(model).to contain_exactly(hash_including(type: :synapse, source_id: 'same'))
  end

  it 'retains the scoped turn after compaction without suppressing a different person or project' do
    register = lambda do |id, owner, project|
      described_class.register_advisory(advisory_id: id, identity: owner, conversation_id: 'c1', exchange_id: 'e1',
                                        selected: { context_key: project, adjustment_ids: ['directive'] })
    end
    with_attribution(max_recent_receipts: 1) do
      expect(register.call('a1', 'alice', 'blue')).to include(registered: true)
      expect(deliver(behavioral_synapse_ids: [], adjustment_ids: ['directive'])).to include(recorded: true)
      propose(advisory_id: 'a2', exchange_id: 'e2')
      expect(deliver(advisory_id: 'a2')).to include(recorded: true)
      described_class.reset!
      expect(described_class.from_apollo(store: store)).to be(true)
      expect(register.call('a3', 'alice', 'blue')).to include(registered: false, reason: :duplicate_receipt)
      expect(register.call('a3', 'alice', 'green')).to include(registered: true)
      expect(register.call('a3', 'other', 'blue')).to include(registered: true)
    end
  end

  it 'matches A response, B response, A correction without touching B' do
    propose
    deliver
    propose(advisory_id: 'b1', identity: 'bob', conversation_id: 'b-conversation')
    deliver(advisory_id: 'b1', identity: 'bob')
    expect(feedback[:receipt]).to include(identity: 'alice', advisory_id: 'a1')
    expect(described_class.status_for(identity: 'bob')).to include(pending: 1, uncertain: 0)
    expect(feedback(identity: 'bob')).to include(claimed: false, reason: :unmatched)
  end

  it 'does not guess the latest receipt across or within a conversation' do
    propose
    deliver
    propose(advisory_id: 'a2', exchange_id: 'e2')
    deliver(advisory_id: 'a2')
    expect(feedback(advisory_id: nil)).to include(claimed: false, reason: :missing_correlation)
    expect(feedback(advisory_id: nil, conversation_id: 'c1')).to include(claimed: false, reason: :ambiguous)
    expect(feedback(advisory_id: nil, in_reply_to: 'e1', conversation_id: 'c1')[:receipt][:advisory_id]).to eq('a1')
  end

  it 'keeps one humans conversations separate even with delayed feedback' do
    propose
    deliver
    propose(advisory_id: 'a2', conversation_id: 'c2', exchange_id: 'e2')
    deliver(advisory_id: 'a2')
    expect(feedback(advisory_id: 'a1', conversation_id: 'c2')).to include(claimed: false, reason: :unmatched)
    expect(feedback(advisory_id: nil, conversation_id: 'c1')[:receipt][:advisory_id]).to eq('a1')
  end

  it 'requires a unique feedback identifier and rejects contradictory human identity' do
    propose
    deliver
    expect(feedback(feedback_id: nil)).to include(claimed: false, reason: :missing_feedback_id)
    result = described_class.claim_feedback(identity: 'alice', store: store,
                                            observation: { identity: 'bob', feedback_id: 'f1', advisory_id: 'a1' })
    expect(result).to include(claimed: false, reason: :identity_mismatch)
  end

  it 'restores pending receipts and completion tombstones through the registered tracker lifecycle' do
    propose
    deliver
    described_class.reset!
    expect(described_class.from_apollo(store: store)).to be true
    expect(feedback).to include(claimed: true)
    expect(described_class.complete_feedback(identity: 'alice', advisory_id: 'a1', feedback_id: 'f1', store: store))
      .to include(completed: true, durable: true)
    described_class.reset!
    described_class.from_apollo(store: store)
    expect(feedback).to include(claimed: false, reason: :duplicate_feedback)
    expect(feedback(feedback_id: 'f2')).to include(claimed: false, reason: :completed)
    expect(deliver).to include(recorded: false, reason: :duplicate_receipt)
  end

  it 'leaves interrupted durable claims uncertain instead of grading again after restart' do
    propose
    deliver
    expect(feedback).to include(claimed: true)
    described_class.reset!
    described_class.from_apollo(store: store)
    expect(feedback(feedback_id: 'retry')).to include(claimed: false, reason: :uncertain)
    expect(described_class.status_for(identity: 'alice')).to include(uncertain: 1, completed: 0)
  end

  it 'applies a smaller proposal limit at the next registration for that owner only' do
    propose(identity: 'bob')
    %w[a1 a2 a3].each { |id| propose(advisory_id: id) }
    with_attribution(max_proposals: 1) do
      expect(propose(advisory_id: 'a4')).to include(registered: true)
      %w[a1 a2 a3].each do |id|
        expect(deliver(advisory_id: id)).to include(recorded: false, reason: :unknown_advisory)
      end
      expect(deliver(advisory_id: 'a4')).to include(recorded: true)
      expect(deliver(identity: 'bob')).to include(recorded: true)
    end
  end

  it 'rejects invalid proposal and receipt limits before changing the pending proposal' do
    propose
    with_attribution(max_proposals: 0) do
      expect { propose(advisory_id: 'another') }.to raise_error(ArgumentError, /max_proposals/)
    end
    with_attribution(max_recent_receipts: 0) do
      expect { deliver }.to raise_error(ArgumentError, /max_recent_receipts/)
    end
    expect(deliver).to include(recorded: true)
  end

  it 'validates the index limit before claiming or persisting feedback' do
    propose
    deliver
    before_claim = store.rows.values.first[:content]
    with_attribution(max_corrections: 0) do
      expect { feedback(explicit_feedback: :negative) }.to raise_error(ArgumentError, /max_corrections/)
    end
    expect(store.rows.values.first[:content]).to eq(before_claim)
    expect(described_class.status_for(identity: 'alice')).to include(pending: 1, uncertain: 0)
    expect(feedback(explicit_feedback: :negative)).to include(claimed: true)
  end

  it 'narrows indexed corrections on read and preserves retired identifiers after restart' do
    corrections = lambda do
      described_class.corrections_for(identity: 'alice', conversation_id: 'c1').map { |item| item[:trace_id] }
    end
    1.upto(3) do |i|
      propose(advisory_id: "a#{i}", exchange_id: "e#{i}")
      deliver(advisory_id: "a#{i}")
      feedback(advisory_id: "a#{i}", feedback_id: "f#{i}", corrected_constraint: "correction #{i}")
      described_class.complete_feedback(identity: 'alice', advisory_id: "a#{i}", feedback_id: "f#{i}", store: store)
    end
    expect(corrections.call).to eq(%w[feedback:f3 feedback:f2 feedback:f1])
    with_attribution(max_corrections: 1) { expect(corrections.call).to eq(['feedback:f3']) }
    expect(corrections.call).to eq(%w[feedback:f3 feedback:f2 feedback:f1])

    with_attribution(max_recent_receipts: 1, max_corrections: 1) do
      propose(advisory_id: 'a4', exchange_id: 'e4')
      expect(deliver(advisory_id: 'a4')).to include(recorded: true)
    end
    expect(corrections.call).to eq(['feedback:f3'])
    described_class.reset!
    expect(described_class.from_apollo(store: store)).to be(true)
    expect(corrections.call).to eq(['feedback:f3'])
    expect(propose).to include(reason: :duplicate_advisory)
    expect(feedback(advisory_id: 'a4', feedback_id: 'f2')).to include(reason: :duplicate_feedback)
    expect(feedback(advisory_id: 'a4', feedback_id: 'f4')).to include(claimed: true)
  end

  it 'bounds explicit corrections on new claims and on hydration independently from receipt retention' do
    with_attribution(max_corrections: 1) do
      1.upto(3) do |i|
        propose(advisory_id: "a#{i}", exchange_id: "e#{i}")
        deliver(advisory_id: "a#{i}")
        expect(feedback(advisory_id: "a#{i}", feedback_id: "f#{i}", explicit_feedback: :negative))
          .to include(claimed: true)
      end
    end
    expect(described_class.corrections_for(identity: 'alice', conversation_id: 'c1').map { |row| row[:trace_id] })
      .to eq(['feedback:f3'])
    described_class.reset!
    with_attribution(max_recent_receipts: 1, max_corrections: 2) do
      expect(described_class.from_apollo(store: store)).to be(true)
    end
    expect(described_class.corrections_for(identity: 'alice', conversation_id: 'c1').map { |row| row[:trace_id] })
      .to eq(%w[feedback:f3 feedback:f2])
    expect(described_class.status_for(identity: 'alice')).to include(uncertain: 3)
    expect(feedback(feedback_id: 'retry')).to include(reason: :uncertain)
  end

  it 'bounds ordinary receipts per owner without losing a correction or reopening a stale claim' do
    with_attribution(max_recent_receipts: 2) do
      propose
      deliver
      feedback(corrected_constraint: 'Use plain text')
      described_class.complete_feedback(identity: 'alice', advisory_id: 'a1', feedback_id: 'f1', store: store)
      propose(advisory_id: 'a2', exchange_id: 'e2')
      deliver(advisory_id: 'a2')
      feedback(advisory_id: 'a2', feedback_id: 'f2')
      3.upto(8) do |index|
        propose(advisory_id: "a#{index}", exchange_id: "e#{index}")
        deliver(advisory_id: "a#{index}")
      end
      propose(advisory_id: 'pending')
      described_class.reset!
      expect(described_class.from_apollo(store: store)).to be(true)
      expect(described_class.status_for(identity: 'alice')).to include(pending: 2, uncertain: 1, completed: 1)
      expect(feedback(advisory_id: 'a2', feedback_id: 'f3')).to include(reason: :uncertain)
      expect(feedback(advisory_id: 'a4', feedback_id: 'f4')).to include(reason: :unmatched)
      expect(feedback(advisory_id: nil, conversation_id: 'c1',
                      feedback_id: 'f5')).to include(reason: :missing_correlation)
      expect(deliver(advisory_id: 'pending')).to include(reason: :unknown_advisory)
      expect(described_class.corrections_for(identity: 'alice', conversation_id: 'c1').first
                            .dig(:content_payload, :corrected_constraint)).to eq('Use plain text')
    end
  end

  context 'when a receipt leaves the live window' do
    around { |example| with_attribution(max_recent_receipts: 1) { example.run } }

    it 'keeps a retired indented identifier spent after current readers restore it' do
      allow(described_class).to receive(:reference_digest).and_wrap_original do |operation, **options|
        operation.call(**options, format: :pretty)
      end
      propose
      deliver
      propose(advisory_id: 'a2', exchange_id: 'e2')
      deliver(advisory_id: 'a2')
      allow(described_class).to receive(:reference_digest).and_call_original
      described_class.reset!
      expect(described_class.from_apollo(store: store)).to be(true)
      expect(propose).to include(registered: false, reason: :duplicate_advisory)
      expect(feedback(advisory_id: nil, exchange_id: 'e1')).to include(claimed: false)
    end

    def reload_receipts(**)
      Legion::Gaia::ResponseAttribution.reset!
      expect(Legion::Gaia::ResponseAttribution.from_apollo(store: store)).to be(true)
    end

    it 'keeps completed feedback and delivery IDs spent across eviction and restart' do
      propose
      deliver
      expect(feedback(explicit_feedback: :positive)).to include(claimed: true)
      expect(described_class.complete_feedback(identity: 'alice', advisory_id: 'a1', feedback_id: 'f1', store: store))
        .to include(completed: true, durable: true)
      propose(advisory_id: 'a2', exchange_id: 'e2')
      deliver(advisory_id: 'a2')

      2.times do |pass|
        reload_receipts if pass.positive?
        expect(described_class.status_for(identity: 'alice')).to include(pending: 1, completed: 0)
        expect(propose).to include(registered: false, reason: :duplicate_advisory)
        expect(deliver).to include(recorded: false, reason: :duplicate_receipt)
        expect(feedback(feedback_id: 'other')).to include(claimed: false, reason: :completed)
        expect(feedback(advisory_id: 'a2')).to include(claimed: false, reason: :duplicate_feedback)
      end

      expect(feedback(advisory_id: 'a2', feedback_id: 'f2')).to include(claimed: true)
      expect(propose(identity: 'bob')).to include(registered: true)
      expect(deliver(identity: 'bob')).to include(recorded: true)
      expect(feedback(identity: 'bob')).to include(claimed: true)
    end

    it 'refuses to transfer an ambiguous delayed reply or artifact vote to a newer delivery' do
      propose
      deliver(response_id: 'reply')
      selected = { adjustment_ids: ['applied'], adjustments: [
        { adjustment_id: 'applied', kind: 'artifact', goal_id: 'g1', scope: 'global' }
      ] }
      described_class.register_advisory(advisory_id: 'a2', identity: 'alice', conversation_id: 'c1',
                                        exchange_id: 'e1', selected: selected)
      expect(deliver(advisory_id: 'a2', response_id: 'reply', behavioral_synapse_ids: [], adjustment_ids: ['applied']))
        .to include(recorded: true, durable: true)

      2.times do |pass|
        reload_receipts if pass.positive?
        expect(feedback(advisory_id: nil, in_reply_to: 'reply', conversation_id: 'c1'))
          .to include(claimed: false, reason: :ambiguous)
        expect(feedback(advisory_id: nil, exchange_id: 'e1')).to include(claimed: false, reason: :ambiguous)
        expect { described_class.delivered_goals(identity: 'alice', conversation_id: 'c1', context_key: 'global') }
          .to raise_error(ArgumentError, /dialogue_scope/)
        expect(described_class.delivered_goals(identity: 'alice', conversation_id: 'c1',
                                               context_key: 'global', dialogue_scope: nil,
                                               response_id: 'reply')).to be_empty
      end

      expect(feedback(advisory_id: 'a2', in_reply_to: 'reply')).to include(claimed: true)
    end

    it 'uses all supplied correlation fields when checking retired rows' do
      propose
      deliver(response_id: 'shared')
      propose(advisory_id: 'a2', exchange_id: 'e2', conversation_id: 'c2')
      deliver(advisory_id: 'a2', response_id: 'shared')
      reload_receipts
      expect(feedback(advisory_id: nil, in_reply_to: 'shared', conversation_id: 'c2'))
        .to include(claimed: true, receipt: hash_including(advisory_id: 'a2'))
    end

    it 'retains only fingerprints of retired identifiers and removes them during owner erasure' do
      propose(advisory_id: 'private-advisory', conversation_id: 'private-thread', exchange_id: 'private-exchange')
      deliver(advisory_id: 'private-advisory', response_id: 'private-response')
      feedback(advisory_id: 'private-advisory', feedback_id: 'private-feedback')
      described_class.complete_feedback(identity: 'alice', advisory_id: 'private-advisory',
                                        feedback_id: 'private-feedback', store: store)
      propose
      deliver
      payload = store.rows.values.first.fetch(:content)
      expect(payload).not_to include('private-')
      markers = Legion::JSON.load(payload).fetch(:tombstones)
      expect(markers.size).to eq(1)
      expect(markers.first.values).to all(match(/\A[0-9a-f]{64}\z/))
      expect(described_class.erase_partner!(identity: 'alice', store: store)).to include(erased: true, durable: true)
      expect(Legion::JSON.load(store.rows.values.first.fetch(:content))[:tombstones]).to be_empty
      reload_receipts
      expect(propose).to include(registered: false, reason: :identity_erased)
    end

    it 'rejects damaged replay history during hydration' do
      propose
      deliver
      row = store.rows.values.first
      snapshot = Legion::JSON.load(row[:content])
      row[:content] = Legion::JSON.dump(snapshot.merge(tombstones: [{ advisory_id: 'bad' }]))
      described_class.reset!
      expect(described_class.from_apollo(store: store)).to be(false)
      expect(feedback).to include(claimed: false, reason: :hydration_failed)
    end
  end

  it 'withholds a failed delivery write from response and goal lookup until the tracker has persisted it' do
    selected = { context_key: 'global', adjustment_ids: ['work'], adjustments: [
      { adjustment_id: 'work', kind: 'artifact', goal_id: 'goal', scope: 'global' }
    ] }
    scope = { identity: 'alice', dialogue_scope: 'epoch' }
    described_class.register_advisory(**scope, advisory_id: 'a1', conversation_id: 'c1', exchange_id: 'e1',
                                               selected: selected)
    store.fail_writes = true
    applied = { adjustment_ids: ['work'], delivery_status: :sent, response_id: 'reply' }
    result = described_class.record_applied(**scope, advisory_id: 'a1', applied: applied, store: store)
    expect(result).to include(recorded: false, durable: false)
    lookup = scope.merge(response_id: 'reply', context_key: 'global')
    expect(described_class.response_conversation(**lookup)).to be_nil
    expect(described_class.delivered_goals(**lookup, conversation_id: 'c1')).to be_empty
    store.fail_writes = false
    expect(Legion::Gaia::TrackerPersistence.flush_tracker(tracker: described_class, store: store)).to be(true)
    expect(described_class.response_conversation(**lookup)).to eq('c1')
    expect(described_class.delivered_goals(**lookup, conversation_id: 'c1')).to eq(['goal'])
    expect(described_class.delivered_goals(**lookup, conversation_id: 'c1', dialogue_scope: 'later')).to be_empty
    expect(feedback(in_reply_to: 'reply', conversation_id: 'c1', dialogue_scope: 'later'))
      .to include(claimed: false, reason: :stale_dialogue)
    expect(feedback(in_reply_to: 'reply', conversation_id: 'c1', dialogue_scope: 'epoch')).to include(claimed: true)
  end

  it 'does not authorize learning before a failed claim write is acknowledged' do
    propose
    deliver
    store.fail_writes = true
    expect(feedback).to include(claimed: false, reason: :persistence_unavailable, uncertain: true)
    expect(described_class).to be_dirty
    store.fail_writes = false
    expect(feedback(feedback_id: 'retry')).to include(claimed: false, reason: :uncertain)
  end

  it 'retains an explicit rejection without storing a blocked constraint or caller-supplied source' do
    marker = 'C' * 64
    propose
    deliver
    result = feedback(corrected_constraint: marker, explicit_feedback: :negative)
    expect(result).to include(claimed: true)
    evidence = result.dig(:receipt, :feedback_evidence)
    expect(evidence).to include(corrected_constraint: nil, source: 'explicit',
                                correction_type: 'explicit_negative_feedback', applied_synapse_ids: ['alice-brief'])
    expect(store.rows.values.first[:content]).not_to include(marker)
  end

  it 'preserves a durable correction through a lower admission quota and rejects a new oversized one' do
    budget = { budget_tokens: 90 }
    propose
    deliver
    expect(feedback(corrected_constraint: budget)).to include(claimed: true)
    described_class.reset!
    with_attribution(max_correction_bytes: 8) do
      expect(described_class.from_apollo(store: store)).to be(true)
      receipt = described_class.corrections_for(identity: 'alice', conversation_id: 'c1').first
      expect(receipt.dig(:content_payload, :corrected_constraint)).to eq(budget)
      propose(advisory_id: 'a2', exchange_id: 'e2')
      deliver(advisory_id: 'a2')
      result = feedback(advisory_id: 'a2', feedback_id: 'f2', corrected_constraint: budget)
      expect(result).to include(claimed: false, reason: :invalid_constraint)
    end
  end

  it 'screens legacy nested fields on hydration without losing a real token budget' do
    marker = 'C' * 64
    propose
    deliver
    supplied = { tone: { nested: marker }, budget_tokens: 90, grant: true, applied_synapse_ids: ['forged'] }
    result = feedback(corrected_constraint: supplied)
    expect(result.dig(:receipt, :feedback_evidence, :corrected_constraint)).to eq(budget_tokens: 90)
    row = store.rows.values.first
    snapshot = Legion::JSON.load(row[:content])
    snapshot[:receipts].values.first[:feedback_evidence][:corrected_constraint] = supplied
    row[:content] = Legion::JSON.dump(snapshot)
    described_class.reset!
    expect(described_class.from_apollo(store: store)).to be(true)
    payload = described_class.corrections_for(identity: 'alice', conversation_id: 'c1').first[:content_payload]
    expect(payload).to include(corrected_constraint: { budget_tokens: 90 }, applied_synapse_ids: ['alice-brief'])
    expect(described_class.to_apollo_entries.first[:content]).not_to include(marker, 'forged')
  end

  it 'reports persistence failure instead of a successful final receipt' do
    propose
    store.fail_writes = true
    expect(deliver).to include(recorded: false, durable: false, reason: :persistence_unavailable)
    expect(described_class).to be_dirty
  end

  it 'does not permit a duplicate feedback ID to grade a different response' do
    propose
    deliver
    expect(feedback).to include(claimed: true)
    propose(advisory_id: 'a2', exchange_id: 'e2')
    deliver(advisory_id: 'a2')
    expect(feedback(advisory_id: 'a2')).to include(claimed: false, reason: :duplicate_feedback)
  end

  it 'retains completed correlation when rejecting ambiguous delayed conversation-only feedback' do
    propose
    deliver
    feedback
    described_class.complete_feedback(identity: 'alice', advisory_id: 'a1', feedback_id: 'f1', store: store)
    propose(advisory_id: 'a2', exchange_id: 'e2')
    deliver(advisory_id: 'a2')
    expect(feedback(advisory_id: nil, conversation_id: 'c1',
                    feedback_id: 'f2')).to include(claimed: false, reason: :ambiguous)
  end

  it 'persists erasure without removing another humans pending receipt' do
    propose
    deliver
    propose(advisory_id: 'b1', identity: 'bob')
    deliver(advisory_id: 'b1', identity: 'bob')
    expect(described_class.erase_partner!(identity: 'alice', store: store)).to include(erased: true, durable: true)
    described_class.reset!
    described_class.from_apollo(store: store)
    expect(propose).to include(registered: false, reason: :identity_erased)
    expect(feedback(identity: 'bob', advisory_id: 'b1')[:receipt][:identity]).to eq('bob')
  end

  it 'keeps an explicit correction effective after completion and restart without a memory cache' do
    old = Legion::Gaia::BehavioralSynapse.crystallize(identity: 'alice', domain: 'format', origin: 'explicit',
                                                      directive: { format: 'table' })
    described_class.register_advisory(advisory_id: 'a1', identity: 'alice', conversation_id: 'c1', exchange_id: 'e1',
                                      selected: { behavioral_synapse_ids: [old[:id]],
                                                  sources: [{ source_id: old[:id], domain: 'format' }] })
    deliver(behavioral_synapse_ids: [old[:id]])
    expect(feedback(explicit_feedback: :negative, corrected_constraint: { format: 'prose' },
                    domain: 'format')).to include(claimed: true)
    described_class.complete_feedback(identity: 'alice', advisory_id: 'a1', feedback_id: 'f1', store: store)
    described_class.reset!
    described_class.from_apollo(store: store)
    allow(Legion::Gaia).to receive(:registry).and_return(nil)
    model = Legion::Gaia::PartnerModel.build(identity: 'alice', conversation_id: 'c1')
    expect(model).to contain_exactly(hash_including(content: { format: 'prose' }, source: :correction))
    expect(Legion::Gaia::Gut.check(identity: 'alice',
                                   draft_stats: { conversation_id: 'c1',
                                                  format: 'table' })[:conflict]).to be true
    expect(Legion::Gaia::Gut.check(identity: 'alice',
                                   draft_stats: { conversation_id: 'c1',
                                                  format: 'prose' })).to eq(conflict: false)
    expect(described_class.corrections_for(identity: 'bob', conversation_id: 'c1')).to eq([])
    expect(described_class.corrections_for(identity: 'alice', conversation_id: 'c2')).to eq([])
  end

  it 'retains a generic rejection as a veto, never a fabricated replacement preference' do
    propose
    deliver
    feedback(explicit_feedback: :negative, content: 'That was not what I wanted')
    described_class.complete_feedback(identity: 'alice', advisory_id: 'a1', feedback_id: 'f1', store: store)
    described_class.reset!
    described_class.from_apollo(store: store)
    correction = described_class.corrections_for(identity: 'alice', conversation_id: 'c1').first
    expect(correction[:content_payload]).to include(source: 'explicit', corrected_constraint: nil,
                                                    applied_synapse_ids: ['alice-brief'])
    rejected = { id: 'alice-brief', identity: 'alice', domain: 'brevity', directive: 'old preference', confidence: 0.9,
                 status: 'active', origin: 'explicit' }
    expect(Legion::Gaia::PartnerModel.build(identity: 'alice', conversation_id: 'c1', synapses: [rejected],
                                            preferences: [])).to eq([])
  end

  it 'does not expose failed durable feedback claims as response-changing corrections' do
    propose
    deliver
    store.fail_writes = true
    expect(feedback(explicit_feedback: :negative, corrected_constraint: 'be brief')).to include(claimed: false)
    expect(described_class.corrections_for(identity: 'alice', conversation_id: 'c1')).to eq([])
  end

  it 'treats missing storage as a failed hydration and refuses subsequent claims' do
    expect(described_class.from_apollo(store: nil)).to be false
    expect(propose).to include(registered: false, reason: :hydration_failed)
    expect(feedback).to include(claimed: false, reason: :hydration_failed)
  end

  it 'preserves the hydration barrier while propagating programming errors' do
    allow(store).to receive(:gaia_entries).and_raise(FrozenError, 'immutable configuration')
    expect { described_class.from_apollo(store: store) }.to raise_error(FrozenError, 'immutable configuration')
    expect(propose).to include(registered: false, reason: :hydration_failed)
    expect { described_class.to_apollo_entries }.to raise_error(IOError, 'attribution hydration unavailable')
    allow(store).to receive(:gaia_entries).and_call_original
    expect(described_class.from_apollo(store: store)).to be true
    expect(propose).to include(registered: true)
  end

  it 'refuses new attribution after failed hydration instead of overwriting unknown tombstones' do
    allow(store).to receive(:gaia_entries).and_return(success: false, results: [])
    expect(described_class.from_apollo(store: store)).to be false
    expect(propose).to include(registered: false, reason: :hydration_failed)
    expect { described_class.to_apollo_entries }.to raise_error(IOError, 'attribution hydration unavailable')
  end

  it 'does not merge erased identities that differ only by case during persistence' do
    propose(identity: 'Alice')
    deliver(identity: 'Alice')
    propose(identity: 'alice')
    deliver(identity: 'alice')
    described_class.erase_partner!(identity: 'Alice', store: store)
    described_class.reset!
    described_class.from_apollo(store: store)
    expect(propose(identity: 'Alice')).to include(registered: false, reason: :identity_erased)
    expect(feedback(identity: 'alice')[:receipt][:identity]).to eq('alice')
  end
end
