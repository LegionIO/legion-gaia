# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Router::AgentBridge do
  subject(:bridge) { described_class.new(worker_id: 'worker-1') }

  let(:session) { Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: :agent) }
  let(:payload) do
    {
      id: 'frame-1', content: 'hello from router', content_type: :text, channel_id: :teams,
      worker_id: 'worker-1', route_token: 'a' * 64, routed_at: Time.now.utc.iso8601(9),
      received_at: Time.utc(2026, 10, 29, 12, 0, 0).iso8601(9), session_continuity_id: 'session-a',
      principal_id: 'principal-a', auth_context: { identity: 'untrusted-alias' },
      metadata: { source_type: :human_direct, conversation_id: 'conversation-a', exchange_id: 'exchange-a' }
    }
  end

  after do
    bridge.stop
    Legion::Gaia.shutdown if Legion::Gaia.started?
    Legion::Gaia::BondRegistry.reset!
  end

  it 'stores the worker ID and starts in stopped state' do
    expect(bridge.worker_id).to eq('worker-1')
    expect(bridge.current_session?(session: nil)).to be(false)
    expect(bridge.started?).to be(false)
  end

  it 'attaches once and revokes its own Mesh session on stop' do
    bridge.start
    first = session
    bridge.start
    expect(bridge.started?).to be(true)
    expect(bridge.current_session?(session: first)).to be(true)
    bridge.stop
    expect(bridge.started?).to be(false)
    expect(first.active?).to be(false)
    expect(Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: :agent)).to be_nil
  end

  it 'closes an attachment cancelled during startup without reviving the bridge' do
    mesh = Legion::Extensions::Mesh::Helpers::GaiaRouter
    allow(mesh).to receive(:attach).and_wrap_original do |original, **arguments|
      attached = original.call(**arguments)
      bridge.stop
      attached
    end
    expect(bridge.start).to be(false)
    expect(bridge.started?).to be(false)
    expect(mesh.session(role: :agent)).to be_nil
    allow(mesh).to receive(:attach).and_call_original
    expect(bridge.start).to be(true)
  end

  it 'does not publish from a stopped bridge' do
    frame = Legion::Gaia::OutputFrame.new(content: 'hello', channel_id: :teams)
    expect(bridge.publish_output(output_frame: frame)).to include(published: false, reason: :not_started)
  end

  it 'rejects an unbooted destination before attempting to parse the frame' do
    expect(bridge.ingest_from_payload(payload: payload)).to include(ingested: false, reason: :gaia_not_started)
    expect(bridge.ingest_from_payload(payload: { content: nil, channel_id: nil }))
      .to include(ingested: false, reason: :gaia_not_started)
  end

  context 'with a live agent' do
    include_context 'a local GAIA input store'

    subject(:bridge) { Legion::Gaia.agent_bridge }

    around do |example|
      Legion::Settings.with_overlay(gaia: { router: { worker_id: 'worker-1' } }) { example.run }
    end

    before do
      store = double('PrivateStore', gaia_entries: { success: true, results: [] }, write_entry: { success: true })
      allow(Legion::Gaia).to receive(:apollo_local_store).and_return(store)
      allow(Legion::LLM).to receive(:started?).and_return(false)
      Legion::Gaia.boot
    end

    it 'preserves owner, correlation, source and original receive time through the flat wire format' do
      transported = Legion::JSON.load(Legion::JSON.dump(payload))
      result = bridge.ingest_from_payload(payload: transported, session: session)
      expect(result).to include(success: true, ingested: true)
      expect(result[:buffer_depth]).to be >= 1
      signal = Legion::Gaia.sensory_buffer.drain.first
      expect(signal).to include(identity: 'principal-a', frame_id: 'frame-1', received_at: Time.utc(2026, 10, 29, 12),
                                conversation_id: 'conversation-a', exchange_id: 'exchange-a',
                                session_continuity_id: 'session-a', source_type: :human_direct)
    end

    it 'rejects wrong-worker, malformed, anonymous and blocked input before ingestion' do
      expect(Legion::Gaia).not_to receive(:ingest)
      expect(bridge.ingest_from_payload(payload: payload.merge(worker_id: 'other'), session: session))
        .to include(ingested: false, reason: :worker_mismatch)
      invalid = [{ id: nil }, { metadata: [] }, { auth_context: 'invalid' }, { channel_capabilities: [nil] },
                 { received_at: 'invalid' }, { route_token: nil }]
      invalid.each do |changes|
        expect(bridge.ingest_from_payload(payload: payload.merge(changes), session: session))
          .to include(ingested: false, reason: :invalid_frame)
      end
      expect(bridge.ingest_from_payload(payload: payload.except(:principal_id), session: session))
        .to include(ingested: false, reason: :unauthorized_identity)
      Legion::Gaia::BondRegistry.record_bond_state!(identity: 'principal-a', state: :revoked)
      expect(bridge.ingest_from_payload(payload: payload, session: session))
        .to include(ingested: false, reason: :unauthorized_identity)
      expect(Legion::Gaia.sensory_buffer).to be_empty
    end

    it 'cannot ingest an old delivery after restarting with the same worker ID' do
      old_session = session
      old_frame = payload.merge(routed_at: (Time.now.utc - 60).iso8601(9))
      old_bridge = bridge
      Legion::Gaia.shutdown
      Legion::Gaia.boot
      current = Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: :agent)
      expect(old_session.active?).to be(false)
      expect(old_bridge.ingest_from_payload(payload: old_frame, session: old_session))
        .to include(ingested: false, reason: :stale_session)
      expect(Legion::Gaia.agent_bridge.ingest_from_payload(payload: old_frame, session: current))
        .to include(ingested: false, reason: :stale_session)
      expect(Legion::Gaia.sensory_buffer).to be_empty
    end

    it 'rechecks the attachment if the worker restarts during interpretation' do
      allow(Legion::Gaia).to receive(:understand_frame) do |*_args, &commit|
        Legion::Gaia.shutdown
        Legion::Gaia.boot
        commit.call(nil)
      end
      expect(bridge.ingest_from_payload(payload: payload, session: session))
        .to include(ingested: false, reason: :stale_session)
      expect(Legion::Gaia.sensory_buffer).to be_empty
    end

    it 'enables the reply only at commit, before control returns to the receiving bridge' do
      expect(session).to receive(:publish_output).once.with(frame: hash_including(
        in_reply_to: 'frame-1', route_token: payload[:route_token], metadata: { identity: 'principal-a' }
      )).and_return(success: true)
      expect(Legion::Gaia).to receive(:ingest).and_wrap_original do |original, **arguments|
        early = Legion::Gaia::OutputFrame.new(
          content: 'early', channel_id: :teams, in_reply_to: 'frame-1', metadata: { identity: 'principal-a' }
        )
        expect(bridge.publish_output(output_frame: early)).to include(published: false, reason: :unmatched_reply)
        result = original.call(**arguments)
        expect(Legion::Gaia.sensory_buffer.size).to eq(1)
        expect(Legion::Gaia.respond(content: 'reply', channel_id: :teams, in_reply_to: 'frame-1'))
          .to include(published: true)
        result
      end
      expect(bridge.ingest_from_payload(payload: payload, session: session)).to include(ingested: true)
      expect(Legion::Gaia.respond(content: 'duplicate', channel_id: :teams, in_reply_to: 'frame-1'))
        .to include(published: false, reason: :unmatched_reply)
    end

    it 'admits a staged frame once, accepting only its exact object for the active session' do
      expect(Legion::Gaia).to receive(:ingest).once.and_wrap_original do |original, **arguments|
        frame = arguments.fetch(:input_frame)
        copy = frame.with(content: frame.content.dup)
        expect(copy).to eq(frame)
        expect(bridge.staged_input?(input_frame: copy, session: session)).to be(false)
        expect(bridge.commit_reply!(input_frame: copy, session: session, accepted: true)).to eq(:stale_session)
        expect(bridge.commit_reply!(input_frame: frame, session: session, accepted: false)).to eq(:not_committed)
        expect(bridge.ingest_from_payload(payload: payload, session: session)).to include(reason: :duplicate)
        expect(bridge.staged_input?(input_frame: frame, session: session)).to be(true)
        result = original.call(**arguments)
        expect(bridge.commit_reply!(input_frame: frame, session: session, accepted: true)).to eq(:stale_session)
        result
      end
      expect(bridge.ingest_from_payload(payload: payload, session: session)).to include(ingested: true)
      expect(Legion::Gaia.sensory_buffer.size).to eq(1)
    end

    it 'preserves the original error if a route cannot be prepared' do
      token = payload.fetch(:route_token)
      allow(token).to receive(:dup).and_raise(IOError, 'route token copy failed')
      expect { bridge.ingest_from_payload(payload: payload, session: session) }
        .to raise_error(IOError, 'route token copy failed')
      expect(Legion::Gaia.sensory_buffer).to be_empty
      expect(bridge.ingest_from_payload(payload: payload.merge(route_token: 'b' * 64), session: session))
        .to include(ingested: true)
    end

    it 'releases an uncommitted route and preserves the ingestion error for the caller' do
      allow(Legion::Gaia).to receive(:ingest).and_raise(IOError, 'ingestion failed')
      expect { bridge.ingest_from_payload(payload: payload, session: session) }
        .to raise_error(IOError, 'ingestion failed')
      allow(Legion::Gaia).to receive(:ingest).and_call_original
      expect(bridge.ingest_from_payload(payload: payload, session: session)).to include(ingested: true)
    end

    it 'does not install routes from caller arguments and releases rejected reservations' do
      forged = Legion::Gaia::InputFrame.new(id: 'frame-1', content: 'example', channel_id: :teams,
                                            principal_id: 'principal-a')
      expect(Legion::Gaia.ingest(input_frame: forged, mesh_session: session))
        .to include(ingested: false, reason: :stale_session)
      excluded = payload.merge(metadata: payload[:metadata].merge(incognito: true))
      expect(bridge.ingest_from_payload(payload: excluded, session: session))
        .to include(ingested: false, reason: :excluded)
      expect(Legion::Gaia.sensory_buffer).to be_empty
      expect(bridge.ingest_from_payload(payload: payload, session: session)).to include(ingested: true)
    end

    it 'reports transport failure without local fallback and sends only the accepted original reply' do
      expect(bridge.ingest_from_payload(payload: payload, session: session)).to include(ingested: true)
      expect(Legion::Gaia.output_router).not_to receive(:route)
      expect(session).to receive(:publish_output).twice.with(frame: hash_including(
        worker_id: 'worker-1', route_token: 'a' * 64, in_reply_to: 'frame-1', channel_id: :teams,
        metadata: { identity: 'principal-a' }, session_continuity_id: 'session-a'
      )).and_return({ success: false, reason: :no_transport }, { success: true })

      expect(Legion::Gaia.respond(content: 'hello', channel_id: :teams, in_reply_to: 'frame-1'))
        .to include(success: false, published: false, reason: :no_transport)
      expect(Legion::Gaia.respond(content: 'hello', channel_id: :teams, in_reply_to: 'frame-1'))
        .to include(success: true, published: true)
      expect(Legion::Gaia.respond(content: 'again', channel_id: :teams, in_reply_to: 'frame-1'))
        .to include(published: false, reason: :unmatched_reply)
    end

    it 'keeps mismatched and revoked replies off the transport' do
      expect(bridge.ingest_from_payload(payload: payload, session: session)).to include(ingested: true)
      expect(session).not_to receive(:publish_output)
      expect(Legion::Gaia.respond(content: 'private', channel_id: :cli, in_reply_to: 'frame-1'))
        .to include(published: false, reason: :unmatched_reply)
      expect(Legion::Gaia.respond(content: 'private', channel_id: :teams, in_reply_to: 'frame-1',
                                  session_continuity_id: 'session-b')).to include(published: false)
      Legion::Gaia::BondRegistry.record_bond_state!(identity: 'principal-a', state: :revoked)
      expect(Legion::Gaia.respond(content: 'private', channel_id: :teams, in_reply_to: 'frame-1'))
        .to include(delivered: false, reason: :identity_blocked)
    end

    it 'reserves a reply once and cannot restore a failed attempt across a session change' do
      expect(bridge.ingest_from_payload(payload: payload, session: session)).to include(ingested: true)
      expect(session).to receive(:publish_output).once do
        expect(Legion::Gaia.respond(content: 'second', channel_id: :teams, in_reply_to: 'frame-1'))
          .to include(published: false, reason: :unmatched_reply)
        bridge.stop
        bridge.start
        { success: false, reason: :no_transport }
      end
      expect(Legion::Gaia.respond(content: 'first', channel_id: :teams, in_reply_to: 'frame-1'))
        .to include(published: false, reason: :no_transport)
      expect(Legion::Gaia.respond(content: 'retry', channel_id: :teams, in_reply_to: 'frame-1'))
        .to include(published: false, reason: :unmatched_reply)
    end

    it 'keeps a second owner from replacing a pending or completed reply destination' do
      expect(bridge.ingest_from_payload(payload: payload, session: session)).to include(ingested: true)
      other = payload.merge(principal_id: 'other', route_token: '9' * 64)
      expect(bridge.ingest_from_payload(payload: other, session: session))
        .to include(ingested: false, reason: :duplicate)
      colliding = Legion::Gaia::InputFrame.new(id: payload[:id], principal_id: 'other', channel_id: :teams,
                                               content: 'another message')
      expect(Legion::Gaia.ingest(input_frame: colliding)).to include(ingested: false, reason: :duplicate)
      expect(session).to receive(:publish_output).with(frame: hash_including(
        metadata: { identity: 'principal-a' }, route_token: payload[:route_token]
      )).and_return(success: true)
      expect(Legion::Gaia.respond(content: 'private', channel_id: :teams, in_reply_to: 'frame-1'))
        .to include(published: true)
      expect(bridge.ingest_from_payload(payload: other, session: session))
        .to include(ingested: false, reason: :duplicate)
      expect(Legion::Gaia.sensory_buffer.size).to eq(1)
    end
  end
end
