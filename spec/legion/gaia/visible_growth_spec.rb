# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::VisibleGrowth do
  before do
    described_class.reset!
    Legion::Gaia::BondRegistry.reset!
    Legion::Gaia::BehavioralSynapse.reset!
    allow(Legion::Gaia).to receive(:registry).and_return(nil)
    allow(Legion::Gaia).to receive(:private_capability?).with(capability: :read).and_return(true)
  end

  after do
    described_class.reset!
    Legion::Gaia::BondRegistry.reset!
    Legion::Gaia::BehavioralSynapse.reset!
  end

  it 'deduplicates a milestone only for the same human, domain and tier transition' do
    expect(described_class.milestone_acknowledgment(identity: 'alice', domain: 'tone',
                                                    old_mode: :observe, new_mode: :filter)).to be_a(String)
    expect(described_class.milestone_acknowledgment(identity: 'alice', domain: 'tone',
                                                    old_mode: :observe, new_mode: :filter)).to be_nil
    expect(described_class.milestone_acknowledgment(identity: 'bob', domain: 'tone',
                                                    old_mode: :observe, new_mode: :filter)).to be_a(String)
    expect(described_class.milestone_acknowledgment(identity: 'alice', domain: 'format',
                                                    old_mode: :observe, new_mode: :filter)).to be_a(String)
    expect(described_class.milestone_acknowledgment(identity: 'alice', domain: 'tone',
                                                    old_mode: :filter, new_mode: :transform)).to be_a(String)
  end

  it 'does not collide identities containing the old delimiter with other domains' do
    expect(described_class.milestone_acknowledgment(identity: 'a:b', domain: 'c', old_mode: :observe,
                                                    new_mode: :filter)).to be_a(String)
    expect(described_class.milestone_acknowledgment(identity: 'a', domain: 'b:c', old_mode: :observe,
                                                    new_mode: :filter)).to be_a(String)
  end

  it 'selects one concurrent receipt, permits its retry and honors a smaller retention window' do
    claim = { identity: 'reader', domain: 'tone', old_mode: :observe, new_mode: :filter }
    start = Queue.new
    workers = Array.new(12) do |index|
      Thread.new do
        start.pop
        id = "candidate-#{index}"
        id if described_class.milestone_acknowledgment(**claim, receipt_id: id)
      end
    end
    workers.size.times { start << true }
    winners = workers.filter_map(&:value)
    expect(winners.size).to eq(1)
    expect(described_class.milestone_acknowledgment(**claim,
receipt_id: winners.first)).to eq(described_class::ADJUSTED)
    expect(described_class.milestone_acknowledgment(**claim, receipt_id: 'other')).to be_nil
    Legion::Settings.with_overlay(gaia: { learning: { attribution: { max_recent_receipts: 1 } } }) do
      described_class.milestone_acknowledgment(**claim, domain: 'format')
      expect(described_class.milestone_acknowledgment(**claim, receipt_id: 'other')).to eq(described_class::ADJUSTED)
    end
  end

  it 'renders a fixed line without assigning a role or treating preparation as delivery' do
    Legion::Gaia::BondRegistry.register(identity: 'alice', bond: :partner, strength: 0.9)
    %w[alice alice bob].each do |person|
      welcome = described_class.onboarding_frame(identity: person)
      expect(welcome).to eq(described_class::PROMPTS.fetch('onboarding').first)
      expect(welcome).not_to match(/partner|node|alice|bob/)
      expect(described_class.graduation_acknowledgment(identity: person))
        .to eq(described_class::PROMPTS.fetch('graduation').first)
    end
  end

  it 'returns uncertainty only for the human whose behavior is still an observed inference' do
    Legion::Gaia::BehavioralSynapse.crystallize(identity: 'alice', domain: 'tone', directive: 'casual',
                                                origin: 'emergent')
    expect(described_class.epistemic_qualifier(identity: 'alice', domain: 'tone')).to be_a(String)
    expect(described_class.epistemic_qualifier(identity: 'bob', domain: 'tone')).to be_nil
  end

  it 'uses explicitly human-scoped imprint state and never the node-global singleton' do
    registry = double('registry')
    alice = Object.new
    alice.define_singleton_method(:imprint_state_for) do |identity:, **|
      raise 'wrong imprint owner' unless identity == 'alice'

      { active: true, observations_count: 2 }
    end
    bob = Object.new
    bob.define_singleton_method(:imprint_state_for) do |identity:, **|
      raise 'wrong imprint owner' unless identity == 'bob'

      { active: false, observations_count: 100 }
    end
    allow(registry).to receive(:runner_instances_for).with(identity: 'alice').and_return(Coldstart_Coldstart: alice)
    allow(registry).to receive(:runner_instances_for).with(identity: 'bob').and_return(Coldstart_Coldstart: bob)
    allow(Legion::Gaia).to receive(:registry).and_return(registry)
    expect(described_class.epistemic_qualifier(identity: 'alice')).to be_a(String)
    expect(described_class.epistemic_qualifier(identity: 'bob')).to be_nil
  end

  it 'uses the configured early observation count only while imprinting is active' do
    allow(Legion::Gaia::Disclosure).to receive(:fetch_imprint_state).and_return(active: true, observations_count: 2)
    expect(described_class.epistemic_qualifier(identity: 'alice')).to include('still figuring out')
    Legion::Settings.with_overlay(gaia: { advisory: { early_imprint_observations: 0 } }) do
      expect(described_class.epistemic_qualifier(identity: 'alice')).to include('still learning your style')
    end
  end

  it 'propagates a frozen-state bug through disclosure and the qualifier' do
    expect(Legion::Gaia).to receive(:mind_imprint).with(identity: 'alice').and_raise(FrozenError, 'immutable state')
    expect { described_class.epistemic_qualifier(identity: 'alice') }.to raise_error(FrozenError, 'immutable state')
  end

  it 'does not generate anonymous relationship messages' do
    expect(described_class.onboarding_frame(identity: nil)).to be_nil
    expect(described_class.graduation_acknowledgment(identity: nil)).to be_nil
    expect(described_class.pain_revert_acknowledgment(identity: nil, domain: 'tone')).to be_nil
    expect(described_class.milestone_acknowledgment(identity: nil, domain: 'tone', old_mode: :observe,
                                                    new_mode: :filter)).to be_nil
  end
end
