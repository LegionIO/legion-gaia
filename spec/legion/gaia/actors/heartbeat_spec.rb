# frozen_string_literal: true

require 'spec_helper'
require 'legion/gaia/actors/heartbeat'

RSpec.describe Legion::Gaia::Actors::Heartbeat do
  it 'retains the diagnostics constant without an independently startable clock' do
    expect(described_class).to be_instance_of(Module)
    expect(described_class).not_to respond_to(:new)
    expect(described_class.instance_methods(false)).to be_empty
  end

  it 'leaves the configured Tick interval intact even with learning disabled' do
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } },
                                  extensions: { tick: { heartbeat_interval: 2.5 } }) do
      Legion::Gaia.boot
      expect(Legion::Settings[:extensions][:tick][:heartbeat_interval]).to eq(2.5)
      expect(Legion::Gaia.mind).to be_nil
      Legion::Gaia.shutdown
    end
  ensure
    Legion::Gaia.shutdown if Legion::Gaia.started?
  end

  it 'cannot override the Tick schedule through a malformed legacy GAIA interval' do
    [nil, 0, -1, Float::INFINITY, 'bad'].each do |interval|
      Legion::Settings.with_overlay(gaia: { heartbeat_interval: interval }) do
        expect(Legion::Settings[:extensions][:tick][:heartbeat_interval]).to eq(1)
      end
    end
  end

  it 'does not offer a tick or work capability from a routing process' do
    Legion::Gaia.boot(mode: :router)
    expect(Legion::Gaia.mind).to be_nil
    expect(Legion::Gaia.heartbeat).to eq(error: :router_only)
    Legion::Gaia.shutdown
    expect(Legion::Gaia.router_mode?).to be(false)
  ensure
    Legion::Gaia.shutdown if Legion::Gaia.started?
  end
end
