# frozen_string_literal: true

require 'spec_helper'
require 'legion/gaia/bond_tracker'
require 'open3'
require 'rbconfig'
require 'tmpdir'

RSpec.describe Legion::Gaia::BondTracker do
  before { Legion::Gaia::BondRegistry.reset! }
  after { Legion::Gaia::BondRegistry.reset! }

  it 'loads independently and delegates to the live registry even when a nested name shadows it' do
    probe = <<~RUBY
      module Legion
        module Gaia
          module BondTracker
            module BondRegistry; end
          end
        end
      end

      require 'legion/gaia/bond_tracker'
      raise 'unexpected instance identity' unless Legion::Gaia.agent_id.nil?

      Legion::Gaia::BondRegistry.register(identity: 'owner', bond: :partner, strength: 0.7)
      raise 'dirty revision missing' unless Legion::Gaia::BondTracker.dirty?

      entry = Legion::Gaia::BondTracker.to_apollo_entries.fetch(0)
      raise 'unexpected agent tag' if entry[:tags].any? { |tag| tag.start_with?('a:') }
      raise 'wrong registry' unless Legion::JSON.load(entry[:content])[:identity] == 'owner'
      begin
        Legion::Gaia::TrackerPersistence.write_entry(entry: entry, store: Legion::Apollo::Local)
        raise 'unscoped storage allowed'
      rescue IOError => e
        raise unless e.message == 'scoped GAIA storage unavailable'
      end
    RUBY
    Dir.mktmpdir do |home|
      env = { 'HOME' => home, 'LEGION_DNS_BOOTSTRAP' => 'false' }
      _out, error, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', probe)
      expect(status).to be_success, error
    end
  end

  it 'serializes the live relationship rather than a disconnected evidence accumulator' do
    Legion::Gaia::BondRegistry.register(identity: 'alice', bond: :partner, strength: 0.7, origin: :earned)
    Legion::Gaia::BondRegistry.reinforce(identity: 'alice')
    state = Legion::JSON.load(described_class.to_apollo_entries.fetch(0).fetch(:content))
    expect(state).to include(identity: 'alice', origin: 'earned', reinforcement_count: 1)
    expect(state[:strength]).to eq(Legion::Gaia::BondRegistry.entry(identity: 'alice')[:strength])
    expect(described_class.dirty?).to be true
  end

  it 'does not clear live changes while serializing or acknowledging an older revision' do
    Legion::Gaia::BondRegistry.register(identity: 'alice', bond: :partner, strength: 0.7)
    revision = described_class.dirty_revision
    described_class.to_apollo_entries
    Legion::Gaia::BondRegistry.reinforce(identity: 'alice')
    described_class.mark_clean!(revision: revision)
    expect(described_class.dirty?).to be true
    described_class.mark_clean!(revision: described_class.dirty_revision)
    expect(described_class.dirty?).to be false
  end
end
