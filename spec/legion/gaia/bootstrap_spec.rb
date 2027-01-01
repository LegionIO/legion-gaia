# frozen_string_literal: true

require 'spec_helper'
require 'concurrent/atomic/atomic_boolean'

RSpec.describe Legion::Gaia, 'installation and relationship bootstrap' do
  include_context 'a verified GAIA partnership'

  let(:input) { { conversation_id: 'arrival', exchange_id: 'one', content: 'Hello from the orchard.' } }
  let(:path) { File.realpath(File.expand_path('../../fixtures/release_review.md', __dir__)) }
  let(:installation) { Legion::Data::Model::Local::Coldstart::BootstrapState.on(database: db).where(id: 1) }

  def status
    described_class.status.fetch(:coldstart)
  end

  it 'keeps the same installation verifier when another refresh overlaps firmware validation' do
    verifier = Legion::Extensions::Coldstart::Helpers::Bootstrap
    revision = verifier.verification
    nested = nil
    refreshing = Concurrent::AtomicBoolean.new(false)
    allow(verifier).to receive(:firmware_checks).and_wrap_original do |method, **args|
      nested = described_class.refresh_bootstrap if refreshing.make_true
      method.call(**args)
    end
    expect(described_class.refresh_bootstrap).to include(success: true, observation_count: 0)
    expect(nested).to include(success: true, observation_count: 0)
    expect(verifier.verification).to equal(revision)
    expect(described_class.sensory_buffer).to be_empty
  end

  it 'starts one installation without inventing evidence or adopting the historical node count' do
    expect(status).to include(started: true, scope: :installation, observation_count: 0, firmware_loaded: true,
                              firmware_checks: { containment: true, authority: true, privacy: true })
    original = installation.get(:started_at_i)
    installation.update(observation_count: 21_375, calibration_state: 'calibrated')
    restart
    expect(described_class.refresh_bootstrap).to include(observation_count: 21_375, imprint_active: false)
    expect(installation.get(:started_at_i)).to eq(original)

    2.times do
      expect(described_class.bootstrap_owner(identity: person))
        .to include(success: true, observations: 0, preferences: 0, references: 0)
    end
    expect(report).to include(observations: 0, preferences: {}, concepts: [], pursuits: [])
    expect(report[:imprint]).to include(observations_count: 0, calibration_state: :not_started)
    expect(described_class.sensory_buffer).to be_empty
    expect(described_class.partner_observations).to be_empty
    expect(Legion::Gaia::BondRegistry.entry(identity: person)).to be_nil
    expect(Legion::Data::Model::Local::Gaia::Observation.on(database: db).count).to eq(0)
    [person, 'other'].each do |owner|
      expect(described_class.observe_turn(**input, identity: owner)).to include(observed: true)
      expect(report(user: owner)[:imprint]).to include(observations_count: 1, calibration_state: :imprinting)
    end
    restart
    expect(described_class.observe_turn(**input, identity: person)).to include(observed: false, reason: :duplicate)
    expect(status).to include(observation_count: 21_377)
    expect(report).to include(observations: 1)
  end

  it 'rolls the installation marker back with the human event and accepts a safe retry once' do
    tracker = Legion::Extensions::Coldstart::Helpers::Bootstrap.instance
    allow(tracker).to receive(:accept_observation).and_wrap_original do |original, **args|
      expect(original.call(**args)).to include(recorded: true)
      raise IOError, 'simulated post-increment failure'
    end
    expect(described_class.observe_turn(**input, identity: person))
      .to include(ingested: false, reason: :storage_unavailable)
    expect(status[:observation_count]).to eq(0)
    expect(report).to include(available: false)
    allow(tracker).to receive(:accept_observation).and_call_original
    expect(described_class.observe_turn(**input, identity: person)).to include(observed: true)
    expect(report[:observations]).to eq(1)
    expect(status[:observation_count]).to eq(1)
  end

  it 'rehydrates an operator-approved project before contact and rechecks it without retaining document contents' do
    scope = { identity: person, project: 'orchard' }
    row = described_class.source_approval(**scope, path: path, approved: true)
    expect(row).to include(approved: true)
    expect(described_class.bootstrap_owner(**scope)).to include(references: 0)
    Legion::Settings.with_overlay(extensions: { knowledge: { approved_sources: [row] } }) do
      restart
      expect(described_class.bootstrap_owner(**scope)).to include(observations: 0, references: 1)
      expect(described_class.bootstrap_owner(identity: 'other', project: 'orchard')).to include(references: 0)
      expect(described_class.bootstrap_owner(identity: person)).to include(references: 0)
      expect(report(project: 'orchard')[:bootstrap]).to include(scope: :relationship, references: 1)
      expect(report[:bootstrap]).to include(references: 0)
      expect(status[:observation_count]).to eq(0)
      snapshots = Legion::Data::Model::Local::Gaia::Mind.on(database: db).select_map(:snapshot)
      expect(snapshots.join).not_to include(path, row[:document_id], 'Dandelion')
    end
    expect(report(project: 'orchard')[:bootstrap]).to include(references: 0)
    restart
    expect(report(project: 'orchard')[:bootstrap]).to include(references: 0)
  end
end
