# frozen_string_literal: true

require 'spec_helper'
require 'legion/gaia/actors/heartbeat'

RSpec.describe Legion::Gaia::Actors::Heartbeat do
  it 'retains the diagnostics constant without an independently startable clock' do
    expect(described_class).to be_instance_of(Module)
    expect(described_class).not_to respond_to(:new)
    expect(described_class.instance_methods(false)).to be_empty
  end

  it 'exposes the configured heartbeat interval even with learning disabled' do
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:gaia).and_return(
      { heartbeat_interval: 2.5, learning: { enabled: false } }
    )
    Legion::Gaia.boot
    expect(Legion::Gaia.settings[:heartbeat_interval]).to eq(2.5)
    expect(Legion::Gaia.mind).to be_nil
    Legion::Gaia.shutdown
  ensure
    Legion::Gaia.shutdown if Legion::Gaia.started?
  end

  it 'normalizes invalid periods before a host can construct a timer' do
    [nil, 0, -1, Float::INFINITY, 'bad'].each do |interval|
      settings = Legion::Gaia::Settings.effective(configured: { heartbeat_interval: interval }, connected: false)
      expect(settings[:heartbeat_interval]).to eq(Legion::Gaia::Settings.default[:heartbeat_interval])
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
