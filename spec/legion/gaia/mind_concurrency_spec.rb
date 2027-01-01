# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Mind, 'concurrent publication' do
  include_context 'a migrated GAIA database'

  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: 'agent-a') }
  let(:mind) { described_class.new(store: store) }
  let(:owner) { 'reader-a' }
  let(:veto) { 'Stop checking rollback for releases.' }

  def observe(id:, project: 'red', content: 'Review the release.', **)
    mind.observe(identity: owner, conversation_id: 'thread', exchange_id: id, event_key: Digest::SHA256.hexdigest(id),
                 project: project, content: content)
  end

  # Interleave a second operation precisely between commit and publication.
  # Both operations run the real transaction and receipt checks.
  def after_commit(id:, **, &action)
    allow(store).to receive(:update).and_wrap_original do |original, **args, &work|
      result = original.call(**args, &work)
      action.call if result[:recorded] && args[:event] == ['input', 'thread', id]
      result
    end
  end

  def attention(id:, receipt:, **)
    scope = { identity: owner, context_key: receipt[:scope], conversation_id: 'thread' }
    signal = scope.merge(source_type: :human_direct, domain: receipt[:task], exchange_id: id)
    observation = scope.merge(observed_exchange_id: id, event_id: receipt[:event_id], generation: receipt[:generation])
    mind.attention_evidence(identity: owner, signals: [signal], observation: observation)
  end

  it 'keeps replay proof bound to the committed content while the cache is still empty' do
    after_commit(id: 'one') do
      expect(observe(id: 'one')).to include(recorded: false, reason: :duplicate, same_turn: true)
      conflict = observe(id: 'one', content: 'A different request.')
      expect(conflict).to include(recorded: false, reason: :duplicate)
      expect(conflict).not_to have_key(:same_turn)
    end
    expect(observe(id: 'one')).to include(recorded: true)
    expect(store.read(identity: owner)[:observations]).to eq(1)
  end

  it 'does not put an erased turn back into the cache when the writer resumes' do
    after_commit(id: 'late') { expect(mind.erase!(identity: owner)).to include(erased: true) }
    expect(observe(id: 'late')).to include(recorded: true)
    expect(mind.instance_variable_get(:@turns).get).to be_empty
    expect(observe(id: 'late')).to include(recorded: false, reason: :identity_blocked)
  end

  it 'retains a newer revocation when an earlier turn publishes late' do
    other = observe(id: 'other', project: 'blue')
    prior = observe(id: 'prior')
    after_commit(id: 'late') { observe(id: 'veto', content: veto) }
    late = observe(id: 'late')
    expect(attention(id: 'prior', receipt: prior)).to be_nil
    expect(attention(id: 'late', receipt: late)).to be_nil
    expect(attention(id: 'other', receipt: other).domain_count).to eq(0)
  end

  it 'leaves the newly admitted turn intact when the revocation publishes last' do
    fresh = nil
    after_commit(id: 'veto') { fresh = observe(id: 'fresh') }
    observe(id: 'veto', content: veto)
    expect(attention(id: 'fresh', receipt: fresh).domain_count).to eq(0)
  end

  it 'ignores cached and delayed inputs after their project epoch changes' do
    first = observe(id: 'prior')
    other = observe(id: 'other', project: 'blue')
    after_commit(id: 'late') do
      store.update(identity: owner) do |state|
        row = state[:contexts].find { |context| context[:key] == first[:scope] }
        row[:work_epoch] = Digest::SHA256.hexdigest('revised history')
        { recorded: true }
      end
    end
    observe(id: 'late')
    %w[prior late].each do |id|
      view = mind.projection(identity: owner, conversation_id: 'thread', exchange_id: id, context_key: first[:scope])
      expect(view[:task]).to be_nil
    end
    expect(attention(id: 'other', receipt: other).domain_count).to eq(0)
  end

  it 'retains a revocation during a duplicate approval' do
    text = 'An approved source.'
    options = { identity: owner, approved: true, content: text, sha256: Digest::SHA256.hexdigest(text) }
    id = mind.approve_reference(**options).fetch(:document_id)
    allow(Legion::Apollo::Local).to receive(:approve_reference).and_wrap_original do |original, **args|
      expect(mind.revoke_reference!(identity: owner, document_id: id)).to include(revoked: true)
      original.call(**args)
    end
    expect(mind.approve_reference(**options)).to include(approved: false, reason: :revoked)
    expect(mind.revoke_reference!(identity: owner, document_id: id)).to include(revoked: false)
  end

  it 'preserves an admission committed as an empty measurement scan finishes' do
    active = described_class.new(store: store) { |owner:| !owner.empty? }
    allow(active).to receive(:recovery_active?).and_return(true)
    admitted = false
    allow(store).to receive(:next_measurement_owner).and_wrap_original do |original, **options|
      candidate = original.call(**options)
      unless admitted
        expect(candidate).to be_nil
        admitted = active.observe(identity: owner, conversation_id: 'thread', exchange_id: 'one',
                                  content: 'Review the release.').fetch(:recorded)
      end
      candidate
    end

    active.recover_measurement
    expect(admitted).to be(true)
    expect(active.measurement_scan_due?).to be(true)
    3.times { active.recover_measurement }
    expect(active.measurement_scan_due?).to be(false)
    state = store.read(identity: owner)
    expect(state[:pending_ticks]).to be_empty
    expect(state.dig(:self, :identity, :model, :vocabulary_patterns, :observations)).to eq(1)
  end

  it 'rolls back markers and state if learning pauses before the transaction can commit' do
    saved = nil
    settings = Legion::Settings[:gaia][:learning]
    saved = [settings, settings[:enabled]]
    event = %w[input thread one]
    expect do
      store.update(identity: owner, event: event) do |state|
        state[:observations] += 1
        settings[:enabled] = false
        { recorded: true }
      end
    end.to raise_error(Legion::Gaia::Mind::Store::InvalidUpdate)
    expect(store.observed?(identity: owner, event: event)).to be(false)
    expect(store.read(identity: owner)).to be_nil
  ensure
    saved.first[:enabled] = saved.last if saved
  end
end
