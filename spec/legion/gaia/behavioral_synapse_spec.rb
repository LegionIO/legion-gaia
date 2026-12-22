# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::BehavioralSynapse do
  before do
    allow(Legion::Gaia).to receive(:agent_id).and_return('agent-one')
    described_class.reset!
    Legion::Gaia::BondRegistry.reset!
  end

  after do
    described_class.reset!
    Legion::Gaia::BondRegistry.reset!
  end

  it 'separates identities and domains even when their colon-joined keys would collide' do
    first = described_class.crystallize(identity: 'a:b', domain: 'c', directive: 'first')
    second = described_class.crystallize(identity: 'a', domain: 'b:c', directive: 'second')
    expect(first[:id]).not_to eq(second[:id])
    expect(described_class.all_for(identity: 'a').map { |entry| entry[:directive] }).to eq(['second'])
    described_class.erase_partner!(identity: 'a')
    expect(described_class.for(identity: 'a:b', domain: 'c')[:directive]).to eq('first')
  end

  it 'requires the same identity to grade a behavior even with a known behavior ID' do
    entry = described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'warm', origin: 'explicit')
    result = described_class.record_outcome(id: entry[:id], identity: 'bob', outcome: :failure)
    expect(result).to eq(found: false)
    expect(described_class.for(identity: 'alice', domain: 'tone')[:confidence]).to eq(0.7)
  end

  it 'grades independent directives during a confidence callback and acknowledges a replay exactly once' do
    tone = described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'warm', origin: 'explicit')
    format = described_class.crystallize(identity: 'alice', domain: 'format', directive: 'plain', origin: 'explicit')
    revision = described_class.dirty_revision
    evidence = { identity: 'alice', id: tone[:id], receipt_id: 'a' * 64, sequence: 1, outcome: :success }
    other = evidence.merge(id: format[:id], receipt_id: 'b' * 64, outcome: :failure)
    confidence = Legion::Extensions::Synapse::Helpers::Confidence
    allow(confidence).to receive(:adjust).and_wrap_original do |method, **args|
      if args[:event] == :success
        expect(described_class.record_outcome(**evidence)).to eq(found: false, reason: :in_progress)
        expect(described_class.record_outcome(**other)).to include(consecutive_failures: 1, replayed: false)
        expect(described_class.for(identity: 'alice', domain: 'tone')).to include(consecutive_successes: 0)
      end
      method.call(**args)
    end

    expect(described_class.record_outcome(**evidence)).to include(consecutive_successes: 1, replayed: false)
    expect(described_class.record_outcome(**evidence)).to include(consecutive_successes: 1, replayed: true)
    expect(confidence).to have_received(:adjust).twice
    expect(described_class.dirty_revision).to eq(revision + 2)
    described_class.mark_clean!(revision: revision)
    expect(described_class.dirty?).to be(true)
  end

  it 'discards an interrupted grade after erasure instead of recreating the directive' do
    entry = described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'warm', origin: 'explicit')
    confidence = Legion::Extensions::Synapse::Helpers::Confidence
    allow(confidence).to receive(:adjust).and_wrap_original do |method, **args|
      Legion::Gaia::BondRegistry.record_bond_state!(identity: 'alice', state: :terminating)
      expect(described_class.erase_partner!(identity: 'alice')).to eq(1)
      method.call(**args)
    end
    result = described_class.record_outcome(id: entry[:id], identity: 'alice', outcome: :failure)
    expect(result).to eq(found: false)
    expect(described_class.erase_partner!(identity: 'alice')).to eq(0)
    expect(described_class.to_apollo_entries).to be_empty
  end

  it 'keeps a new instruction when an older hydration finishes late' do
    scope = { identity: 'alice', domain: 'tone', origin: 'explicit' }
    described_class.crystallize(**scope, directive: 'warm')
    rows = described_class.to_apollo_entries
    store = double('local store')
    allow(store).to receive(:gaia_entries) do
      described_class.crystallize(**scope, directive: 'formal')
      { success: true, results: rows }
    end
    expect(described_class.from_apollo(store: store)).to be(true)
    expect(described_class.for(identity: 'alice', domain: 'tone')).to include(directive: 'formal')
  end

  it 'dampens repeatedly rejected behavior instead of strengthening the rejected directive' do
    entry = described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'warm', origin: 'explicit')
    3.times { described_class.record_outcome(id: entry[:id], identity: 'alice', outcome: :failure) }
    result = described_class.for(identity: 'alice', domain: 'tone')
    expect(result).to include(status: 'dampened', confidence: 0.29, consecutive_successes: 0)
    mode = Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: result[:confidence])
    expect(mode).to eq(:observe)
  end

  it 'does not allow snapshot consumers to rewrite live behavior' do
    entry = described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'warm',
                                        evidence_trace_ids: ['trace'])
    entry[:directive].replace('hostile')
    entry[:evidence_trace_ids].first.replace('other')
    expect(described_class.for(identity: 'alice',
                               domain: 'tone')).to include(directive: 'warm',
                                                           evidence_trace_ids: ['trace'])
  end

  it 'preserves an established directive when crystallization is repeated' do
    first = described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'warm')
    second = described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'hostile')
    expect(second).to include(id: first[:id], directive: 'warm')
  end

  it 'requires independent evidence before a proposed habit is eligible for selection' do
    first = described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'warm',
                                        evidence_trace_ids: ['choice-1'])
    same = described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'warm',
                                       evidence_trace_ids: ['choice-1'])
    expect(same).to include(observe_only: true, id: first[:id], evidence_trace_ids: ['choice-1'])
    expect(described_class.record_outcome(id: first[:id], identity: 'alice', outcome: :success)).to eq(found: false)

    confirmed = described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'warm',
                                            evidence_trace_ids: ['choice-2'])
    expect(confirmed).to include(observe_only: false, id: first[:id], confidence: 0.3, consecutive_successes: 0)
    expect(confirmed[:evidence_trace_ids]).to eq(%w[choice-1 choice-2])
  end

  it 'applies the active evidence budget when merging a batch that confirms a habit' do
    observe = lambda do |ids|
      described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'casual', evidence_trace_ids: ids)
    end
    observe.call(['first'])
    Legion::Settings.with_overlay(gaia: { behavior: { max_evidence: 2 } }) do
      expect(observe.call(%w[second third])).to include(observe_only: false,
                                                        evidence_trace_ids: %w[second third])
    end
    expect(described_class.for(identity: 'alice', domain: 'tone')[:evidence_trace_ids]).to eq(%w[second third])
  end

  it 'rejects an excessive live evidence budget before the first observation is recorded' do
    Legion::Settings.with_overlay(gaia: { behavior: { max_evidence: 33 } }) do
      expect do
        described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'casual')
      end.to raise_error(ArgumentError, /max_evidence/)
    end
    expect(described_class.all_for(identity: 'alice')).to be_empty
  end

  it 'matches the task router at each autonomy boundary' do
    modes = [0.299, 0.3, 0.6, 0.8].map do |score|
      Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: score)
    end
    expect(modes).to eq(%i[observe filter transform autonomous])
    adjusted = Legion::Extensions::Synapse::Helpers::Confidence.adjust(confidence: 0.7, event: :failure,
                                                                       consecutive_successes: 80)
    expect(adjusted).to be_within(0.001).of(0.65)
  end

  it 'checks live corroboration and dampening rules without dropping previously stored evidence' do
    add = lambda do |id|
      described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'warm',
                                  evidence_trace_ids: [id])
    end
    add.call('one')
    confirmed = add.call('two')
    expect(confirmed[:observe_only]).to be(false)
    Legion::Settings.with_overlay(gaia: { behavior: { min_confirmations: 3, failure_limit: 1,
                                                      dampened_confidence: 0.1 } }) do
      expect(described_class.for(identity: 'alice', domain: 'tone')[:observe_only]).to be(true)
      expect(described_class.record_outcome(id: confirmed[:id], identity: 'alice', outcome: :success))
        .to eq(found: false)
      expect(add.call('two')[:observe_only]).to be(true)
      expect(add.call('three')[:observe_only]).to be(false)
      expect(described_class.record_outcome(id: confirmed[:id], identity: 'alice', outcome: :failure))
        .to include(status: 'dampened', confidence: 0.1)
    end
    Legion::Settings.with_overlay(gaia: { behavior: { max_evidence: 2 } }) do
      expect(described_class.all_for(identity: 'alice').first[:evidence_trace_ids]).to eq(%w[two three])
      snapshot = described_class.to_apollo_entries.first
      expect(Legion::JSON.load(snapshot[:content])[:evidence_trace_ids]).to eq(%w[one two three])
    end
    expect(described_class.for(identity: 'alice', domain: 'tone')[:evidence_trace_ids]).to eq(%w[one two three])
  end

  it 'replaces explicit instructions without grading the replacement with delayed feedback for its predecessor' do
    first = described_class.crystallize(identity: 'alice', domain: 'tone', origin: 'explicit', directive: 'warm')
    current = described_class.crystallize(identity: 'alice', domain: 'tone', origin: 'explicit', directive: 'formal')
    expect(current[:id]).not_to eq(first[:id])
    expect(described_class.record_outcome(id: first[:id], identity: 'alice', outcome: :failure)).to eq(found: false)
    repeated = described_class.crystallize(identity: 'alice', domain: 'tone', origin: 'explicit', directive: 'formal')
    expect(repeated[:id]).to eq(current[:id])
    inferred = described_class.crystallize(identity: 'alice', domain: 'tone', origin: 'emergent', directive: 'friendly')
    expect(inferred[:directive]).to eq('formal')
  end

  it 'decays confidence by elapsed time without confusing feedback counts' do
    past = Time.utc(2026, 1, 1)
    allow(Time).to receive(:now).and_return(past)
    described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'warm', origin: 'explicit')
    allow(Time).to receive(:now).and_return(past + 86_400)
    result = described_class.for(identity: 'alice', domain: 'tone')
    expect(result[:confidence]).to be < 0.7
    expect(result[:consecutive_successes]).to eq(0)
    expect(result[:last_reinforced_at]).to eq(past)
    expect(result[:last_decay_at]).to eq(past + 86_400)
  end

  it 'decays working memory once for each elapsed hour even when lex-synapse has no emotional weight' do
    past = Time.utc(2026, 1, 1)
    allow(Time).to receive(:now).and_return(past)
    described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'warm', origin: 'explicit')
    allow(Time).to receive(:now).and_return(past + 5400)
    expect(described_class.all_for(identity: 'alice').first[:confidence]).to be_within(0.0001).of(0.7 * 0.998)
    expect(described_class.for(identity: 'alice', domain: 'tone')[:confidence]).to be_within(0.0001).of(0.7 * 0.998)
    allow(Time).to receive(:now).and_return(past + 7200)
    expect(described_class.all_for(identity: 'alice').first[:confidence]).to be_within(0.0001).of(0.7 * (0.998**2))
  end

  it 'blocks reads and writes after consent revocation' do
    entry = described_class.crystallize(identity: 'alice', domain: 'tone', directive: 'warm')
    Legion::Gaia::BondRegistry.record_bond_state!(identity: 'alice', state: :revoked)
    expect(described_class.for(identity: 'alice', domain: 'tone')).to be_nil
    expect(described_class.all_for(identity: 'alice')).to be_empty
    expect(described_class.crystallize(identity: 'alice', domain: 'other', directive: 'new')).to be_nil
    expect(described_class.record_outcome(id: entry[:id], identity: 'alice', outcome: :success)).to eq(found: false)
  end

  it 'hydrates the latest valid domain snapshot and not another identity with the same domain' do
    time = Time.now.utc.iso8601
    base = { id: 'old', identity: 'alice', domain: 'tone', directive: 'old', confidence: 0.3,
             origin: 'emergent', status: 'active', last_reinforced_at: time, created_at: time }
    rows = [
      { id: 3, content: Legion::JSON.dump(base.merge(directive: 'current', confidence: 0.7)),
        updated_at: '2026-10-02' },
      { id: 1, content: Legion::JSON.dump(base), updated_at: '2026-10-01' },
      { id: 2, content: Legion::JSON.dump(base.merge(id: 'bob', identity: 'bob', directive: 'other')),
        updated_at: '2026-10-01' },
      { id: 4, content: Legion::JSON.dump(base.merge(confidence: 'invalid')), updated_at: '2026-10-03' },
      { id: 5, content: Legion::JSON.dump(base.merge(identity_key: 'another-owner')), updated_at: '2026-10-04' }
    ]
    agent = Legion::Gaia::TrackerPersistence.agent_tag
    domain = Legion::Gaia::TrackerPersistence.domain_tag(domain: 'tone')
    rows.each do |row|
      data = Legion::JSON.load(row[:content])
      key = Legion::Gaia::TrackerPersistence.identity_tag(identity: data[:identity])
      row[:tags] = Legion::Gaia::BehavioralSynapse::TO_APOLLO_TAGS + [key, agent, domain]
      row[:content] = Legion::JSON.dump({ identity_key: key, agent_tag: agent }.merge(data))
      row.merge!(source_channel: 'gaia', access_scope: 'private')
    end
    store = double('local store', gaia_entries: { success: true, results: rows })
    expect(described_class.from_apollo(store: store)).to be true
    expect(described_class.for(identity: 'alice', domain: 'tone')).to include(directive: 'current', confidence: 0.7)
    expect(described_class.for(identity: 'bob', domain: 'tone')[:directive]).to eq('other')
  end
end
