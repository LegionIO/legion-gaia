# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, '.shutdown' do
  let(:store) { double('PrivateStore', gaia_entries: { success: true, results: [] }, write_entry: { success: true }) }
  let(:persistence) { Legion::Gaia::TrackerPersistence }
  let(:bonds) { Legion::Gaia::BondRegistry }

  before do
    allow(Legion::Gaia::Mind::Store).to receive(:open).and_return(nil)
    allow(Legion::Gaia::ChannelAdapter).to receive(:adapter_classes).and_return([])
    allow(Legion::Gaia::Registry.instance).to receive(:discover)
    allow(described_class).to receive(:apollo_local_store).and_return(store)
  end

  after do
    next unless described_class.started? || described_class.shutdown_retryable?

    allow(described_class).to receive(:apollo_local_store).and_return(store)
    allow(store).to receive(:write_entry).and_return(success: true)
    allow(persistence).to receive(:flush_all).and_call_original
    described_class.shutdown
  end

  it 'retains dirty trackers and blocks new work until the final write is acknowledged' do
    described_class.boot(agent_id: 'agent-one')
    bonds.register(identity: 'reader', bond: :partner)
    channels = described_class.channel_registry
    allow(channels).to receive(:stop_all).and_call_original
    expect(described_class.output_router).not_to receive(:route)
    allow(store).to receive(:write_entry).and_return({ success: false }, { success: true })

    expect(described_class.shutdown).to eq(stopped: false, quiescing: true, retryable: true,
                                           reason: :tracker_flush_failed)
    expect(described_class.shutdown_pending?).to be(true)
    expect(described_class.shutdown_retryable?).to be(true)
    expect(described_class.started?).to be(false)
    expect(described_class.boot(agent_id: 'agent-two')).to include(started: false, reason: :shutting_down)
    expect(described_class.heartbeat).to eq(error: :not_started)
    expect(described_class.respond(content: 'later', channel_id: :cli)).to include(delivered: false)
    expect(persistence.registered_trackers).to have_key(:bonds)
    expect(bonds.dirty?).to be(true)
    expect(channels).not_to have_received(:stop_all)

    expect(described_class.shutdown).to eq(stopped: true, quiescing: false)
    expect(described_class.shutdown_pending?).to be(false)
    expect(described_class.shutdown_retryable?).to be(false)
    expect(persistence.registered_trackers).to be_empty
    expect(store).to have_received(:write_entry).twice
    expect(channels).to have_received(:stop_all).once
  end

  it 'does not discard a newer revision when an older snapshot succeeds' do
    described_class.boot(agent_id: 'agent-one')
    bonds.register(identity: 'reader', bond: :partner)
    writes = []
    allow(store).to receive(:write_entry) do |content:, **|
      writes << Legion::JSON.load(content)[:reinforcement_count]
      bonds.reinforce(identity: 'reader') if writes.one?
      { success: true }
    end

    expect(described_class.shutdown).to include(stopped: false, retryable: true)
    expect(bonds.dirty?).to be(true)
    expect(described_class.shutdown).to include(stopped: true)
    expect(writes).to eq([0, 1])
  end

  it 'releases the finalizer for retry without replacing a raised storage exception' do
    described_class.boot(agent_id: 'agent-one')
    error = IOError.new('storage unavailable')
    allow(persistence).to receive(:flush_all).and_raise(error)
    expect { described_class.shutdown }.to(raise_error { |raised| expect(raised).to equal(error) })
    expect(described_class.shutdown_retryable?).to be(true)
    allow(persistence).to receive(:flush_all) do
      expect(described_class.shutdown_retryable?).to be(false)
      expect(described_class.shutdown).to eq(stopped: false, quiescing: true)
      true
    end
    expect(described_class.shutdown).to include(stopped: true)
    expect(persistence).to have_received(:flush_all).twice
  end

  it 'leaves a failed deferred finalization retryable after the last heartbeat exits' do
    release = worker = nil
    entered = Queue.new
    release = Queue.new
    described_class.boot(agent_id: 'agent-one')
    allow(persistence).to receive(:flush_all).and_return(false, true)
    allow(described_class).to receive(:execute_heartbeat) do
      entered << true
      raise 'heartbeat release timeout' unless release.pop(timeout: 4)

      { results: {} }
    end
    worker = Thread.new { described_class.heartbeat }
    expect(entered.pop(timeout: 2)).to be(true)
    Legion::Settings.with_overlay(gaia: { shutdown: { heartbeat_wait_timeout: 0.01 } }) do
      expect(described_class.shutdown).to eq(stopped: false, quiescing: true)
    end
    expect(described_class.shutdown_retryable?).to be(false)
    expect(persistence).not_to have_received(:flush_all)
    release << true
    expect(worker.join(2)&.value).to eq(results: {})
    expect(described_class.shutdown_pending?).to be(true)
    expect(described_class.shutdown_retryable?).to be(true)
    expect(described_class.shutdown).to include(stopped: true)
    expect(persistence).to have_received(:flush_all).twice
  ensure
    release << true if release
    worker&.join(2)
  end

  it 'can reclaim shutdown when the heartbeat wait is interrupted before handing off finalization' do
    described_class.boot(agent_id: 'agent-one')
    error = Interrupt.new('interrupted wait')
    allow(described_class).to receive(:wait_for_active_heartbeats).and_raise(error)
    expect { described_class.shutdown }.to(raise_error(Interrupt) { |raised| expect(raised).to equal(error) })
    expect(described_class.shutdown_pending?).to be(true)
    expect(described_class.shutdown_retryable?).to be(true)
    allow(described_class).to receive(:wait_for_active_heartbeats).and_call_original
    expect(described_class.shutdown).to include(stopped: true)
  end

  it 'waits for a previously hydrated store that disappeared' do
    described_class.boot(agent_id: 'agent-one')
    bonds.register(identity: 'reader', bond: :partner)
    allow(described_class).to receive(:apollo_local_store).and_return(nil, store)
    expect(described_class.shutdown).to include(stopped: false, retryable: true)
    expect(bonds.dirty?).to be(true)
    expect(described_class.shutdown).to include(stopped: true)
  end

  it 'allows an agent that never had a database to stop without a flush' do
    allow(described_class).to receive(:apollo_local_store).and_return(nil)
    described_class.boot
    expect(persistence).not_to receive(:flush_all)
    expect(described_class.shutdown).to eq(stopped: true, quiescing: false)
    expect(described_class.shutdown_retryable?).to be(false)
  end
end
