# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Router::RouterBridge do
  subject(:bridge) do
    described_class.new(channel_registry: channel_registry, allowed_worker_ids: %w[worker-a worker-b])
  end

  let(:channel_registry) { Legion::Gaia::ChannelRegistry.new }
  let(:cli_adapter) do
    adapter = Legion::Gaia::Channels::CliAdapter.new
    adapter.start
    adapter
  end
  let(:session) { Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: :router) }
  let(:input_frame) do
    Legion::Gaia::InputFrame.new(
      content: 'hello', channel_id: :teams,
      auth_context: { aad_object_id: 'oid-1', tenant_id: 'tenant-1', identity: 'untrusted-alias' },
      metadata: { conversation_id: 'conv-1' }
    )
  end
  let(:cli_frame) do
    Legion::Gaia::InputFrame.new(
      content: 'private', channel_id: :cli, principal_id: 'principal-a',
      session_continuity_id: 'session-a', auth_context: { identity: 'alias', token: 'do not forward' }
    )
  end

  before do
    Legion::Gaia::BondRegistry.reset!
    channel_registry.register(adapter: cli_adapter)
  end

  after do
    bridge.stop
    Legion::Gaia.shutdown if Legion::Gaia.started?
    Legion::Gaia::BondRegistry.reset!
  end

  def send_request(frame:, **)
    owner = frame.authenticated_identity
    bridge.worker_routing.register(identity: owner, worker_id: 'worker-a')
    sent = nil
    expect(session).to receive(:publish_input) do |frame:, worker_id:, **|
      expect(worker_id).to eq('worker-a')
      expect(Legion::Extensions::Mesh::Helpers::GaiaRouter.valid_frame?(role: :agent, payload: frame)).to be(true)
      sent = Legion::JSON.load(Legion::JSON.dump(frame))
      { success: true }
    end
    result = bridge.route_inbound(input_frame: frame)
    expect(result).to include(success: true, routed: true, worker_id: 'worker-a', frame_id: frame.id)
    expect(result).not_to have_key(:delivered)
    expect(sent[:auth_context]).not_to have_key(:token)
    {
      id: 'answer', in_reply_to: frame.id, content: 'response text', content_type: :text,
      channel_id: frame.channel_id, worker_id: 'worker-a', route_token: sent.fetch(:route_token),
      session_continuity_id: frame.session_continuity_id, metadata: { identity: owner }
    }
  end

  it 'owns only a Mesh attachment for its lifetime' do
    expect(bridge.started?).to be(false)
    bridge.start
    expect(bridge.started?).to be(true)
    expect(session.active?).to be(true)
    bridge.stop
    expect(bridge.started?).to be(false)
    expect(session.active?).to be(false)
  end

  it 'returns not_started before activation' do
    expect(bridge.route_inbound(input_frame: input_frame)).to include(routed: false, reason: :not_started)
    expect(bridge.route_outbound(payload: {})).to include(delivered: false, reason: :not_started)
  end

  context 'with an attached router' do
    before { bridge.start }

    it 'rejects an unassigned route without retaining the frame or promising later delivery' do
      expect(Legion::Gaia::OfflineHandler).not_to receive(:handle_offline_delivery)
      expect(channel_registry).not_to receive(:deliver)
      expect(session).not_to receive(:publish_input)
      expect(bridge.route_inbound(input_frame: input_frame))
        .to include(success: false, routed: false, reason: :worker_not_found, queued: false)
      expect(Legion::Gaia::OfflineHandler.pending_count(worker_id: 'teams:tenant-1:oid-1')).to eq(0)
      bridge.stop
      expect(Legion::Gaia::OfflineHandler.pending_count(worker_id: 'teams:tenant-1:oid-1')).to eq(0)
    end

    it 'routes the native tenant identity to the registered worker only' do
      bridge.worker_routing.register(identity: 'untrusted-alias', worker_id: 'worker-b')
      result = send_request(frame: input_frame)
      expect(result[:metadata]).to eq(identity: 'teams:tenant-1:oid-1')
    end

    it 'reports a failed handoff without claiming a route or creating a usable reply token' do
      bridge.worker_routing.register(identity: 'principal-a', worker_id: 'worker-a')
      sent = nil
      expect(session).to receive(:publish_input) do |frame:, **|
        sent = frame
        { success: false, reason: :no_transport }
      end
      expect(bridge.route_inbound(input_frame: cli_frame)).to include(routed: false, reason: :no_transport)
      forged = { id: 'reply', content: 'private', channel_id: :cli, in_reply_to: cli_frame.id,
                 route_token: sent[:route_token], worker_id: 'worker-a', metadata: { identity: 'principal-a' },
                 session_continuity_id: 'session-a' }
      expect(bridge.route_outbound(payload: forged, session: session)).to include(delivered: false)
      expect(cli_adapter.last_output).to be_nil
    end

    it 'refuses missing, conflicting and revoked identities before routing' do
      expect(session).not_to receive(:publish_input)
      missing = Legion::Gaia::InputFrame.new(channel_id: :teams, content: 'hello', auth_context: { identity: 'alias' })
      expect(bridge.route_inbound(input_frame: missing)).to include(routed: false, reason: :unauthorized_identity)
      inconsistent = input_frame.with(metadata: { tenant_id: 'different' })
      expect(bridge.route_inbound(input_frame: inconsistent)).to include(routed: false, reason: :invalid_frame)
      Legion::Gaia::BondRegistry.record_bond_state!(identity: 'principal-a', state: :revoked)
      expect(bridge.route_inbound(input_frame: cli_frame)).to include(routed: false, reason: :unauthorized_identity)
    end

    it 'delivers a reply through its original channel once, keyed by principal and not an alias' do
      bridge.worker_routing.register(identity: 'alias', worker_id: 'worker-b')
      payload = send_request(frame: cli_frame)
      expect(bridge.route_outbound(payload: payload, session: session))
        .to include(success: true, delivered: true, channel_id: :cli, frame_id: 'answer')
      expect(bridge.route_outbound(payload: payload, session: session))
        .to include(delivered: false, reason: :unmatched_reply)
      expect(cli_adapter.drain_output).to eq(['response text'])
    end

    it 'keeps a delivery claim exclusive while another channel completes independently' do
      first = send_request(frame: cli_frame)
      second = send_request(frame: input_frame)
      entered = Queue.new
      release = Queue.new
      expect(channel_registry).to receive(:deliver).twice do |output_frame:|
        if output_frame.channel_id == :cli
          entered << true
          raise 'delivery fixture timed out' unless release.pop(timeout: 8)
        end
        { delivered: true, channel_id: output_frame.channel_id }
      end
      slow = Thread.new { bridge.route_outbound(payload: first, session: session) }
      expect(entered.pop(timeout: 3)).to be(true)
      fast = Thread.new do
        [bridge.route_outbound(payload: first, session: session),
         bridge.route_outbound(payload: second, session: session)]
      end
      expect(fast.join(3)).to equal(fast)
      expect(fast.value.first).to include(delivered: false, reason: :unmatched_reply)
      expect(fast.value.last).to include(delivered: true, channel_id: :teams)
      release << true
      expect(slow.value).to include(delivered: true, channel_id: :cli)
    ensure
      release&.push(true)
      slow&.join
      fast&.join
    end

    it 'restores only its own claim after an adapter exception and never across a restart' do
      payload = send_request(frame: cli_frame)
      expect(channel_registry).to receive(:deliver).ordered.and_raise(IOError, 'adapter failed')
      expect { bridge.route_outbound(payload: payload, session: session) }.to raise_error(IOError, 'adapter failed')
      expect(channel_registry).to receive(:deliver).ordered do
        bridge.stop
        bridge.start
        bridge.worker_routing.register(identity: 'principal-a', worker_id: 'worker-a')
        { delivered: false, error: :offline }
      end
      expect(bridge.route_outbound(payload: payload, session: session)).to include(delivered: false, error: :offline)
      current = Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: :router)
      expect(bridge.route_outbound(payload: payload, session: current)).to include(reason: :unmatched_reply)
    end

    it 'checks the exact worker binding again after a callback changes it' do
      payload = send_request(frame: cli_frame)
      allow(Legion::Gaia::BondRegistry).to receive(:blocked?) do |identity:|
        bridge.worker_routing.register(identity: identity, worker_id: 'worker-a')
        false
      end
      expect(channel_registry).not_to receive(:deliver)
      expect(bridge.route_outbound(payload: payload, session: session)).to include(reason: :unmatched_reply)
    end

    it 'prevents a worker from replacing the owner or selecting another destination' do
      payload = send_request(frame: cli_frame)
      invalid = [{ worker_id: 'worker-b' }, { worker_id: 'unlisted' }, { in_reply_to: 'other' },
                 { route_token: 'b' * 64 }, { session_continuity_id: 'other' }, { channel_id: :teams },
                 { metadata: { identity: 'other' } }, { metadata: { identity: 'principal-a', proactive: true } },
                 { metadata: { identity: 'principal-a', conversation_id: 'other' } }]
      invalid.each do |changes|
        expect(bridge.route_outbound(payload: payload.merge(changes), session: session))
          .to include(success: false, delivered: false, reason: :unmatched_reply)
      end
      expect(cli_adapter.last_output).to be_nil
      expect(bridge.route_outbound(payload: payload, session: session)).to include(delivered: true)
    end

    it 'rejects late replies after removal even when the same worker is registered again' do
      payload = send_request(frame: cli_frame)
      bridge.worker_routing.unregister(identity: 'principal-a')
      bridge.worker_routing.register(identity: 'principal-a', worker_id: 'worker-a')
      expect(bridge.route_outbound(payload: payload, session: session)).to include(delivered: false)
      expect(cli_adapter.last_output).to be_nil
    end

    it 'rechecks lifecycle policy at delivery' do
      payload = send_request(frame: cli_frame)
      Legion::Gaia::BondRegistry.record_bond_state!(identity: 'principal-a', state: :terminating)
      expect(bridge.route_outbound(payload: payload, session: session)).to include(delivered: false)
      expect(cli_adapter.last_output).to be_nil
    end

    it 'does not let an old attachment or a prior reply token cross a restart' do
      payload = send_request(frame: cli_frame)
      old_session = session
      bridge.stop
      bridge.start
      current = Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: :router)
      expect(current).not_to equal(old_session)
      expect(bridge.route_outbound(payload: payload, session: old_session))
        .to include(delivered: false, reason: :stale_session)
      expect(bridge.route_outbound(payload: payload, session: current)).to include(delivered: false)
      expect(cli_adapter.last_output).to be_nil
    end

    it 'reports an adapter error and retains authorization for an explicit retry' do
      adapter = instance_double(Legion::Gaia::Channels::TeamsAdapter, channel_id: :teams, started?: true)
      channel_registry.register(adapter: adapter)
      payload = send_request(frame: input_frame)
      allow(adapter).to receive(:translate_outbound).and_return({ type: 'text', text: 'response text' })
      expect(adapter).to receive(:deliver).twice.with(
        rendered_content: { type: 'text', text: 'response text' }, conversation_id: 'conv-1', tenant_id: 'tenant-1'
      ).and_return({ error: :no_conversation_reference }, { delivered: true })

      result = bridge.route_outbound(payload: payload, session: session)
      expect(result).to include(success: false, delivered: false, error: :no_conversation_reference,
                                channel_id: :teams, frame_id: 'answer')
      expect(bridge.route_outbound(payload: payload, session: session)).to include(delivered: true)
    end

    it 'consumes the reply token only when the Teams request has a successful status' do
      adapter = instance_double(Legion::Gaia::Channels::TeamsAdapter, channel_id: :teams, started?: true)
      channel_registry.register(adapter: adapter)
      payload = send_request(frame: input_frame)
      allow(adapter).to receive(:translate_outbound).and_return({ type: 'text', text: 'response text' })
      expect(adapter).to receive(:deliver).twice.with(
        rendered_content: { type: 'text', text: 'response text' }, conversation_id: 'conv-1', tenant_id: 'tenant-1'
      ).and_return({ status: 401, result: {} }, { status: 200, result: { id: 'sent' } })

      expect(bridge.route_outbound(payload: payload, session: session)).to include(success: false, delivered: false)
      expect(bridge.route_outbound(payload: payload, session: session)).to include(success: true, delivered: true)
      expect(bridge.route_outbound(payload: payload, session: session))
        .to include(delivered: false, reason: :unmatched_reply)
    end

    it 'reports an unavailable adapter to the Mesh consumer' do
      payload = send_request(frame: cli_frame.with(channel_id: :unknown))
      expect(bridge.route_outbound(payload: payload, session: session))
        .to include(delivered: false, reason: :no_adapter)
    end
  end

  it 'relays authenticated router input before local interpretation and rejects recursive Mesh calls' do
    Legion::Gaia.boot(mode: :router)
    router = Legion::Gaia.router_bridge
    router.worker_routing.register(identity: 'principal-a', worker_id: 'worker-a')
    expect(Legion::Gaia).not_to receive(:understand_frame)
    expect(session).to receive(:publish_input).once.and_return(success: true)
    expect(Legion::Gaia.ingest(input_frame: cli_frame)).to include(routed: true, ingested: false)
    expect(Legion::Gaia.ingest(input_frame: cli_frame, mesh_session: session))
      .to include(ingested: false, reason: :stale_session)
    Legion::Gaia.shutdown
    expect(session.active?).to be(false)
    expect(router.worker_routing.size).to eq(0)
  end
end
