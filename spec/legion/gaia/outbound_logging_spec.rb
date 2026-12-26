# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'GAIA outbound logging' do
  let(:logger) { instance_spy(Legion::Logging::TaggedLogger) }
  let(:channels) { Legion::Gaia::ChannelRegistry.new }
  let(:gate) { Legion::Gaia::NotificationGate.new }
  let(:context) { { conv_id: 'room', exchange_id: 'turn' } }
  let(:metadata) { { identity: 'owner', conversation_id: 'room', exchange_id: 'turn' } }
  let(:frame) do
    Legion::Gaia::OutputFrame.new(content: 'sample reply', channel_id: :cli, in_reply_to: 'input', metadata: metadata)
  end

  before { Legion::Gaia::BondRegistry.reset! }
  after { Legion::Gaia::BondRegistry.reset! }

  it 'reports a new session once and permits reentrant reads from the logger' do
    store = Legion::Gaia::SessionStore.new(ttl: 300)
    allow(store).to receive(:log).and_return(logger)
    allow(logger).to receive(:info) { store.size }
    first = store.find_or_create(identity: 'owner')
    expect(store.find_or_create(identity: 'owner')).to eq(first)
    expect(logger).to have_received(:info).with(include('action=created')).once
    expect(logger).to have_received(:debug).with(include('Session reused'))
    expect(store.prune_expired).to eq(0)
    expect(logger).to have_received(:info).once
  end

  it 'preserves correlation from delay to confirmed delivery and leaves idle passes quiet' do
    adapter = Legion::Gaia::Channels::CliAdapter.new
    adapter.start
    channels.register(adapter: adapter)
    router = Legion::Gaia::OutputRouter.new(channel_registry: channels, notification_gate: gate)
    [channels, gate, router].each { |recipient| allow(recipient).to receive(:log).and_return(logger) }
    gate.update_presence(availability: 'Busy')
    expect(router.route(output_frame: frame)).to include(delivered: false, reason: :delayed)
    expect(logger).to have_received(:info).with(include('Notification queued'), **context)
    expect(router.process_delayed).to be_empty
    expect(logger).to have_received(:info).once
    gate.update_presence(availability: 'Available')
    expect(router.process_delayed).to contain_exactly(a_hash_including(delivered: true))
    expect(logger).to have_received(:info).with(include('Notification dequeued', 'decision=deliver'), **context)
    expect(logger).to have_received(:info).with(include('Channel delivery confirmed', 'duration_ms='), **context)
    expect(router.process_delayed).to be_empty
    expect(logger).to have_received(:info).exactly(3).times
  end

  it 'preserves a failed delivery instead of reporting success for an unregistered channel' do
    allow(channels).to receive(:log).and_return(logger)
    result = channels.deliver(output_frame: frame)
    expect(result).to eq(delivered: false, channel_id: :cli, reason: :no_adapter)
    expect(logger).to have_received(:warn).with(include('reason=no_adapter'), **context)
    expect(logger).not_to have_received(:info)
  end

  it 'distinguishes retention for review from a confirmed operator reply' do
    dispatcher = Legion::Gaia::ProactiveDispatcher.new
    allow(dispatcher).to receive(:log).and_return(logger)
    expect(dispatcher.queue_intent(intent: metadata)).to include(queued: true)
    expect(dispatcher.process_pending).to be_empty
    expect(logger).to have_received(:info).with(include('Proactive request queued'), **context)
    expect(logger).not_to have_received(:info).with(include('delivered'), **context)
    expect(dispatcher.dispatch_with_gate(intent: metadata)).to include(delivered: false, reason: :no_bound_reply)
    expect(logger).to have_received(:warn).with(include('reason=no_bound_reply'), **context)
  end

  it 'distinguishes Mesh publication from channel delivery using the original request correlation' do
    bridge = Legion::Gaia::Router::RouterBridge.new(channel_registry: channels, allowed_worker_ids: ['worker-a'])
    allow(bridge).to receive(:log).and_return(logger)
    bridge.start
    bridge.worker_routing.register(identity: 'owner', worker_id: 'worker-a')
    request = Legion::Gaia::InputFrame.new(content: 'sample input', channel_id: :cli, principal_id: 'owner',
                                           metadata: metadata)
    session = Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: :router)
    token = nil
    allow(session).to receive(:publish_input) do |frame:, **|
      token = frame.fetch(:route_token)
      { success: true }
    end
    expect(bridge.route_inbound(input_frame: request)).to include(routed: true)
    expect(logger).to have_received(:info).with(include('Mesh input published'), **context)
    response = {
      id: 'reply', in_reply_to: request.id, content: 'sample reply', channel_id: :cli, worker_id: 'worker-a',
      content_type: :text, route_token: token, metadata: { identity: 'owner' }
    }
    expect(bridge.route_outbound(payload: response, session: session)).to include(delivered: false)
    expect(logger).to have_received(:warn).with(include('Mesh reply unconfirmed'), **context)
    adapter = Legion::Gaia::Channels::CliAdapter.new
    adapter.start
    channels.register(adapter: adapter)
    expect(bridge.route_outbound(payload: response, session: session)).to include(delivered: true)
    expect(logger).to have_received(:info).with(include('Mesh reply delivered'), **context).once
  ensure
    bridge&.stop
  end
end
