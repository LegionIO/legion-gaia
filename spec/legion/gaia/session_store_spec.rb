# frozen_string_literal: true

RSpec.describe Legion::Gaia::SessionStore do
  subject(:store) { described_class.new(ttl: 3600) }

  describe '#find_or_create' do
    it 'creates a new session for a new identity' do
      session = store.find_or_create(identity: 'user@example.com')
      expect(session.identity).to eq('user@example.com')
      expect(session.id).to match(/\A[0-9a-f-]{36}\z/)
    end

    it 'returns existing session for known identity' do
      first = store.find_or_create(identity: 'user@example.com')
      second = store.find_or_create(identity: 'user@example.com')
      expect(second.id).to eq(first.id)
    end

    it 'creates separate sessions for different identities' do
      a = store.find_or_create(identity: 'alice')
      b = store.find_or_create(identity: 'bob')
      expect(a.id).not_to eq(b.id)
    end

    context 'UUID-based identity' do
      let(:uuid) { '3f6c1234-0000-0000-0000-000000000000' }

      it 'uses UUID directly without downcasing' do
        session = store.find_or_create(identity: uuid)
        expect(session.identity).to eq(uuid)
      end

      it 'returns same session on repeated lookup by UUID' do
        first = store.find_or_create(identity: uuid)
        second = store.find_or_create(identity: uuid)
        expect(second.id).to eq(first.id)
      end
    end

    it 'keeps opaque identities case-sensitive' do
      first = store.find_or_create(identity: 'Alice')
      second = store.find_or_create(identity: 'alice')
      expect(second.id).not_to eq(first.id)
    end

    it 'does not merge principals that share a display name' do
      first = store.find_or_create(identity: 'alias-a')
      second = store.find_or_create(identity: 'a1b2c3d4-0000-0000-0000-000000000001',
                                    canonical_name: 'alias-a')
      expect(second.id).not_to eq(first.id)
      expect(store.find_or_create(identity: 'alias-a').id).to eq(first.id)
    end

    it 'resumes a session only for its authenticated owner' do
      first = store.find_or_create(identity: 'alice')
      store.touch(session_id: first.id, channel_id: :cli)
      resumed = store.find_or_create(identity: 'alice', session_continuity_id: first.id)
      intruder = store.find_or_create(identity: 'bob', session_continuity_id: first.id)
      expect(resumed.id).to eq(first.id)
      expect(resumed.channel_history).to eq([:cli])
      expect(intruder.id).not_to eq(first.id)
      expect(intruder.identity).to eq('bob')
      expect(intruder.channel_history).to be_empty
    end

    it 'does not let edits to caller-owned strings transfer session ownership' do
      owner = +'alice'
      first = store.find_or_create(identity: owner)
      owner.replace('bob')
      other = store.find_or_create(identity: owner, session_continuity_id: first.id)
      expect(other.id).not_to eq(first.id)
      expect(first.identity).to eq('alice')
      expect(first.identity).to be_frozen
      expect(first.id).to be_frozen
      expect(store.find_or_create(identity: 'alice').id).to eq(first.id)
    end

    it 'cannot authenticate an anonymous caller with a session identifier' do
      session = store.find_or_create(identity: 'alice')
      expect { store.find_or_create(identity: nil, session_continuity_id: session.id) }
        .to raise_error(ArgumentError, 'identity is required')
    end

    it 'does not resume expired continuity even for its owner' do
      first = store.find_or_create(identity: 'alice')
      allow(Time).to receive(:now).and_return(first.last_active_at + 3601)
      resumed = store.find_or_create(identity: 'alice', session_continuity_id: first.id)
      expect(resumed.id).not_to eq(first.id)
      expect(store.session(session_id: first.id)).to be_nil
    end
  end

  describe '#touch' do
    it 'updates last_active_at' do
      session = store.find_or_create(identity: 'user')
      original = session.last_active_at
      sleep(0.01)
      updated = store.touch(session_id: session.id, channel_id: :cli)
      expect(updated.last_active_at).to be > original
    end

    it 'tracks channel history' do
      session = store.find_or_create(identity: 'user')
      store.touch(session_id: session.id, channel_id: :cli)
      store.touch(session_id: session.id, channel_id: :teams)
      updated = store.session(session_id: session.id)
      expect(updated.channel_history).to include(:cli, :teams)
    end

    it 'returns nil for unknown session' do
      expect(store.touch(session_id: 'nonexistent')).to be_nil
    end
  end

  describe '#session' do
    it 'retrieves a session by id' do
      session = store.find_or_create(identity: 'user')
      expect(store.session(session_id: session.id)).to eq(session)
    end
  end

  describe '#remove' do
    it 'removes a session' do
      session = store.find_or_create(identity: 'user')
      store.remove(session_id: session.id)
      expect(store.session(session_id: session.id)).to be_nil
      expect(store.size).to eq(0)
    end

    it 'removes the owner lookup along with its session' do
      session = store.find_or_create(identity: 'alice')
      store.remove(session_id: session.id)
      expect(store.find_or_create(identity: 'alice').id).not_to eq(session.id)
    end
  end

  describe '#size' do
    it 'returns session count' do
      expect(store.size).to eq(0)
      store.find_or_create(identity: 'a')
      store.find_or_create(identity: 'b')
      expect(store.size).to eq(2)
    end
  end

  describe '#prune_expired' do
    it 'removes expired sessions' do
      expired_store = described_class.new(ttl: 0)
      expired_store.find_or_create(identity: 'old')
      sleep(0.01)
      pruned = expired_store.prune_expired
      expect(pruned).to eq(1)
      expect(expired_store.size).to eq(0)
    end
  end

  describe '#erase_partner!' do
    it 'removes all sessions for the given identity' do
      store.find_or_create(identity: 'alice')
      store.find_or_create(identity: 'bob')
      store.erase_partner!(identity: 'alice')
      expect(store.size).to eq(1)
    end

    it 'leaves sessions for other identities untouched' do
      bob_session = store.find_or_create(identity: 'bob')
      store.find_or_create(identity: 'alice')
      store.erase_partner!(identity: 'alice')
      expect(store.session(session_id: bob_session.id)).not_to be_nil
    end

    it 'erases a UUID-keyed session by identity' do
      uuid = 'cccccccc-0000-0000-0000-000000000001'
      session = store.find_or_create(identity: uuid)
      store.erase_partner!(identity: uuid)
      expect(store.session(session_id: session.id)).to be_nil
      expect(store.size).to eq(0)
    end

    it 'erases X and leaves Y when both present' do
      x_session = store.find_or_create(identity: 'x_user')
      y_session = store.find_or_create(identity: 'y_user')
      store.erase_partner!(identity: 'x_user')
      expect(store.session(session_id: x_session.id)).to be_nil
      expect(store.session(session_id: y_session.id)).not_to be_nil
    end

    it 'is a no-op for an unknown identity' do
      store.find_or_create(identity: 'alice')
      expect { store.erase_partner!(identity: 'unknown_person') }.not_to raise_error
      expect(store.size).to eq(1)
    end

    it 'does not erase a different principal with the same display name' do
      first = store.find_or_create(identity: 'alias-a')
      second = store.find_or_create(identity: 'principal-2', canonical_name: 'alias-a')
      store.erase_partner!(identity: 'principal-2')
      expect(store.session(session_id: second.id)).to be_nil
      expect(store.session(session_id: first.id)).to eq(first)
    end
  end
end
