# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'sequel/extensions/migration'
require 'legion/apollo/local'
require 'legion/gaia/bond_tracker'
require 'legion/extensions/agentic/inference/prediction'

RSpec.describe Legion::Gaia::DeathProtocol do
  let(:db) { Sequel.sqlite }
  let(:store) { Legion::Apollo::Local }
  let(:bonds) { Legion::Gaia::BondRegistry }
  let(:lifecycle_tags) { Legion::Gaia::BondRegistry::LIFECYCLE_TAGS }
  let(:behavior) { Legion::Gaia::BehavioralSynapse }
  let(:persistence) { Legion::Gaia::TrackerPersistence }
  let(:memory) { Legion::Extensions::Agentic::Memory::Trace::Client.new }

  def store_contact(identity:, agent_id:, **)
    result = memory.store_trace(
      type: :episodic, identity: identity, agent_id: agent_id, content_payload: { identity: identity },
      domain_tags: ['partner_interaction', "partner:#{identity}"]
    )
    expect(result).to include(success: true, stored: true, durable: true)
    { identity: identity, agent_id: agent_id, trace_id: result.fetch(:trace_id) }
  end

  before do
    local_db = db
    stub_const('Legion::Data::Local', Module.new do
      define_singleton_method(:connected?) { |**| true }
      define_singleton_method(:connection) { |**| local_db }
      define_singleton_method(:register_migrations) do |name:, path:, **|
        Sequel::TimestampMigrator.new(local_db, path, table: :"schema_migrations_#{name}").run
      end
    end)
    trace_root = Gem.loaded_specs.fetch('lex-agentic-memory').gem_dir
    Legion::Data::Local.register_migrations(
      name: :memory, path: File.join(trace_root, 'lib/legion/extensions/agentic/memory/trace/local_migrations')
    )
    store.start
    bonds.reset!
    behavior.reset!
    persistence.reset!
    allow(Legion::Gaia).to receive(:apollo_local_store).and_return(store)
    Legion::Gaia.boot(agent_id: 'agent-one')
    Legion::Gaia::AuditObserver.instance.reset!
    %w[a a:b].each do |identity|
      bonds.register(identity: identity, bond: :partner, strength: 0.8)
      behavior.crystallize(identity: identity, domain: 'tone', directive: "private #{identity}", origin: 'explicit')
    end
    persistence.flush_all(store: store)
  end

  after do
    Legion::Gaia.shutdown if Legion::Gaia.started?
    store.reset!
    bonds.reset!
    behavior.reset!
    persistence.reset!
    db.disconnect
  end

  it 'requires explicit confirmation before changing a relationship' do
    expect { described_class.terminate_bond!(identity: 'a', confirm: false, store: store) }
      .to raise_error(ArgumentError)
    expect(bonds.partner?(identity: 'a')).to be true
  end

  it 'only exposes the explicit destructive command and requires the confirmation keyword' do
    expect(described_class).not_to respond_to(:terminate_bond)
    expect { described_class.terminate_bond!(identity: 'a', store: store) }.to raise_error(ArgumentError, /confirm/)
    expect(bonds.partner?(identity: 'a')).to be true
  end

  it 'does not erase anything when the privacy barrier write fails' do
    allow(store).to receive(:write_entry).and_call_original
    allow(store).to receive(:write_entry).with(hash_including(tags: include('gaia_lifecycle')))
                                         .and_return(success: false)
    result = described_class.terminate_bond!(identity: 'a', confirm: true, store: store)
    expect(result).to include(terminated: false, durable: false, reason: :barrier_not_persisted)
    expect(bonds.terminating?(identity: 'a')).to be true
    expect(bonds.entry(identity: 'a')).not_to be_nil
    expect(persistence.entries_for(store: store, tags: Legion::Gaia::BehavioralSynapse::TO_APOLLO_TAGS).map do |row|
      Legion::JSON.load(row[:content])[:identity]
    end)
      .to contain_exactly('a', 'a:b')
  end

  it 'rejects a competing termination or revocation while unrelated owners remain available' do
    release = first = duplicate = nil
    entered = Queue.new
    release = Queue.new
    allow(Legion::Gaia).to receive(:erase_source_approvals!).and_wrap_original do |method, **args|
      entered << true
      raise 'erasure fixture timed out' unless release.pop(timeout: 8)

      method.call(**args)
    end
    operation = -> { described_class.terminate_bond!(identity: 'a', confirm: true, store: store) }
    first = Thread.new(&operation)
    expect(entered.pop(timeout: 3)).to be(true)
    expect(bonds.terminating?(identity: 'a')).to be(true)
    duplicate = Thread.new(&operation)
    expect(duplicate.join(3)&.value).to include(terminated: false, durable: false, reason: :in_progress)
    expect(bonds.persist_lifecycle(identity: 'a', state: :revoked, store: store)).to be(false)
    expect(bonds.reinforce(identity: 'a')).to be_nil
    expect(bonds.reinforce(identity: 'a:b')).to include(reinforcement_count: 1)
    release << true
    expect(first.join(3)&.value).to include(terminated: true, durable: true)
    expect(persistence.entries_for(store: store, tags: lifecycle_tags).size).to eq(1)
  ensure
    release << true if release
    first&.join(3)
    duplicate&.join(3)
  end

  it 'keeps the durable and live state pending until the final marker is acknowledged' do
    allow(store).to receive(:write_entry).and_wrap_original do |method, **args|
      next method.call(**args) unless args[:tags].include?('gaia_lifecycle')
      next method.call(**args) unless Legion::JSON.load(args[:content])[:state] == 'terminated'

      { success: false }
    end
    result = described_class.terminate_bond!(identity: 'a', confirm: true, store: store)
    expect(result).to include(terminated: false, durable: false)
    expect(bonds.terminating?(identity: 'a')).to be(true)
    entries = persistence.entries_for(store: store, tags: lifecycle_tags)
    expect(entries.map { |row| Legion::JSON.load(row[:content])[:state] }).to eq(['terminating'])
    allow(store).to receive(:write_entry).and_call_original
    expect(described_class.resume_pending(store: store).fetch('a')).to include(terminated: true, durable: true)
    expect(bonds.terminated?(identity: 'a')).to be(true)
  end

  it 'physically erases the exact identity while preserving another identity and its state after restart' do
    result = described_class.terminate_bond!(identity: 'a', confirm: true, store: store)
    expect(result).to include(terminated: true, durable: true)
    expect(result[:receipt][:local_snapshots]).to include(erased: true, durable: true)
    expect(result[:receipt][:preferences]).to include(erased: true)
    knowledge = Legion::Data::Model::Local::Apollo::Knowledge.on(database: db)
    expect(knowledge.where(expires_at: '9999-12-31T23:59:59.999Z').count).to eq(1)
    bonds.reset!
    behavior.reset!
    expect(persistence.hydrate_all(store: store)).to be true
    expect(bonds.terminated?(identity: 'a')).to be true
    expect(bonds.entry(identity: 'a')).to be_nil
    expect(behavior.all_for(identity: 'a')).to be_empty
    expect(bonds.partner?(identity: 'a:b')).to be true
    expect(behavior.for(identity: 'a:b', domain: 'tone')[:directive]).to eq('private a:b')
    expect(bonds.register(identity: 'a', bond: :partner, strength: 1.0)).to be_nil
  end

  it 'keeps termination incomplete across restart when expired agentless history remains' do
    owner = "i:#{Digest::SHA256.hexdigest('a')[0, 62]}"
    written = store.write_entry(content: 'opaque legacy snapshot', tags: ['self-knowledge', 'bond', owner],
                                source_channel: 'gaia', access_scope: 'private',
                                expires_at: '2000-01-01T00:00:00.000Z')
    expect(written[:success]).to be(true)
    knowledge = Legion::Data::Model::Local::Apollo::Knowledge.on(database: db)
    retained = knowledge.tracker_snapshots(tags: [owner]).all

    result = described_class.terminate_bond!(identity: 'a', confirm: true, store: store)
    expect(result).to include(terminated: false, durable: false)
    expect(result.dig(:receipt, :local_snapshots))
      .to include(erased: false, durable: false, scoped_erased: true, reason: :legacy_snapshots_present)
    expect(knowledge.tracker_snapshots(tags: [owner]).all).to eq(retained)
    expect(bonds.terminating?(identity: 'a')).to be(true)

    Legion::Gaia.shutdown
    Legion::Gaia.boot(agent_id: 'agent-one')
    expect(bonds.terminating?(identity: 'a')).to be(true)
    expect(bonds.terminated?(identity: 'a')).to be(false)
    expect(bonds.partner?(identity: 'a:b')).to be(true)
    expect(knowledge.tracker_snapshots(tags: [owner]).all).to eq(retained)
  end

  it 'erases the scoped preference history and preserves the other partner through a full restart' do
    %w[a a:b].each do |identity|
      written = Legion::Extensions::Mesh::Helpers::PreferenceProfile.store_preference(
        owner_id: identity, agent_id: 'agent-one', domain: 'tone', value: 'casual'
      )
      expect(written).to include(stored: true)
    end

    result = described_class.terminate_bond!(identity: 'a', confirm: true)
    expect(result).to include(terminated: true, durable: true)
    expect(result.dig(:receipt, :preferences)).to include(erased: true, traces_deleted: 1)
    Legion::Gaia.shutdown
    Legion::Gaia.boot(agent_id: 'agent-one')

    expect(bonds.terminated?(identity: 'a')).to be true
    survivor = Legion::Extensions::Mesh::Helpers::PreferenceProfile.effective_preferences(
      owner_id: 'a:b', agent_id: 'agent-one'
    )
    expect(survivor).to contain_exactly(hash_including(domain: 'tone', value: 'casual'))
  end

  it 'clears pending predictions only for the terminated agent and partner' do
    runner = Legion::Gaia.registry.runner_instances_for(identity: 'a').fetch(:Prediction_Prediction)
    runner.predict(identity: 'a', agent_id: 'agent-one', mode: :functional_mapping)
    runner.predict(identity: 'a', agent_id: 'agent-two', mode: :functional_mapping)
    runner.predict(identity: 'a:b', agent_id: 'agent-one', mode: :functional_mapping)

    result = described_class.terminate_bond!(identity: 'a', confirm: true, store: store)

    expect(result).to include(terminated: true)
    expect(result.dig(:receipt, :Prediction_Prediction)).to include(erased: true, predictions_erased: 1)
    expect(runner.pending_predictions(identity: 'a', agent_id: 'agent-one')[:count]).to eq(0)
    expect(runner.pending_predictions(identity: 'a', agent_id: 'agent-two')[:count]).to eq(1)
    expect(runner.pending_predictions(identity: 'a:b', agent_id: 'agent-one')[:count]).to eq(1)
  end

  it 'requires durable Memory erasure even when discovery omits the runner and retries on boot' do
    target = store_contact(identity: 'a', agent_id: 'agent-one')
    other_owner = store_contact(identity: 'a:b', agent_id: 'agent-one')
    other_agent = store_contact(identity: 'a', agent_id: 'agent-two')
    allow(Legion::Gaia.registry).to receive(:runner_instances_for).and_wrap_original do |method, **args|
      method.call(**args).except(:Memory_Traces)
    end
    allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:local_database).and_return(nil)

    result = described_class.terminate_bond!(identity: 'a', confirm: true, store: store)
    expect(result).to include(terminated: false, durable: false)
    expect(result.dig(:receipt,
                      :Memory_Traces)).to include(erased: false, durable: false, reason: :local_store_unavailable)
    expect(bonds.terminating?(identity: 'a')).to be true
    expect(Legion::Gaia.partner_scope(identity: 'a')).to be_nil

    allow(Legion::Extensions::Agentic::Memory::Trace).to receive(:local_database).and_call_original
    expect(memory.trace(**target)).to include(found: true)
    Legion::Gaia.shutdown
    Legion::Gaia.boot(agent_id: 'agent-one')
    expect(bonds.terminated?(identity: 'a')).to be true
    expect(memory.trace(**target)).to include(success: true, found: false)
    expect(memory.trace(**other_owner)).to include(found: true)
    expect(memory.trace(**other_agent)).to include(found: true)
    retry_result = described_class.resume_pending(store: store).fetch('a')
    expect(retry_result.dig(:receipt, :Memory_Traces)).to include(erased: true, durable: true, count: 0)
  end

  it 'rejects partial, inapplicable and wrong-owner receipts from Memory' do
    target = store_contact(identity: 'a', agent_id: 'agent-one')
    allow(Legion::Extensions::Agentic::Memory::Trace::Client).to receive(:new).and_return(memory)
    allow(memory).to receive(:erase_partner!).and_return(
      { success: true, erased: true, identity: 'a', durable: false },
      { not_applicable: true },
      { success: true, erased: true, identity: 'a:b', durable: true }
    )
    3.times do
      result = described_class.terminate_bond!(identity: 'a', confirm: true, store: store)
      expect(result).to include(terminated: false, durable: false)
      expect(result.dig(:receipt, :Memory_Traces)).to include(erased: false, durable: false)
      expect(bonds.terminating?(identity: 'a')).to be true
    end
    expect(memory.trace(**target)).to include(found: true)
  end

  it 'retries managed source cleanup with the same owner after erasing the mind and restarting' do
    owner = Legion::Gaia.partner_scope(identity: 'a', allow_paused: true)
    expect(owner).to match(/\A[0-9a-f]{64}\z/)
    approvals = instance_double(Legion::Extensions::Knowledge::Helpers::ApprovalFile)
    allow(Legion::Extensions::Knowledge::Helpers::ApprovalFile).to receive(:new).and_return(approvals)
    allow(approvals).to receive(:records).and_return([])
    expect(approvals).to receive(:erase_owner!).with(agent_id: 'agent-one', owner: owner).twice.and_return(false, true)

    result = described_class.terminate_bond!(identity: 'a', confirm: true, store: store)
    expect(result).to include(terminated: false, durable: false)
    expect(result.dig(:receipt, :mind)).to include(erased: true, durable: true)
    expect(result.dig(:receipt, :source_approvals)).to include(erased: false, durable: false)
    expect(bonds.terminating?(identity: 'a')).to be true
    Legion::Gaia.shutdown
    Legion::Gaia.boot(agent_id: 'agent-one')
    expect(bonds.terminated?(identity: 'a')).to be true
    expect(bonds.partner?(identity: 'a:b')).to be true
    expect(Legion::Gaia.partner_scope(identity: 'a', allow_paused: true)).to be_nil
  end

  it 'retains a durable barrier across process loss between journal commit and erasure' do
    expect(bonds.persist_lifecycle(identity: 'a', state: :terminating, store: store)).to be true
    bonds.reset!
    behavior.reset!
    expect(persistence.hydrate_all(store: store)).to be true
    expect(bonds.terminating?(identity: 'a')).to be true
    expect(bonds.entry(identity: 'a')).to be_nil
    expect(behavior.all_for(identity: 'a')).to be_empty
    result = described_class.resume_pending(store: store)
    expect(result['a']).to include(terminated: true, durable: true)
    expect(persistence.entries_for(store: store, tags: Legion::Gaia::BehavioralSynapse::TO_APOLLO_TAGS).map do |row|
      Legion::JSON.load(row[:content])[:identity]
    end)
      .to eq(['a:b'])
  end

  it 'reports partial erasure honestly and completes it on retry' do
    allow(Legion::Gaia).to receive(:erase_attribution!).and_return(erased: false, durable: false)
    result = described_class.terminate_bond!(identity: 'a', confirm: true, store: store)
    expect(result).to include(terminated: false, durable: false)
    expect(bonds.terminating?(identity: 'a')).to be true
    bonds.reset!
    behavior.reset!
    persistence.hydrate_all(store: store)
    expect(bonds.terminating?(identity: 'a')).to be true
    allow(Legion::Gaia).to receive(:erase_attribution!).and_call_original
    expect(described_class.resume_pending(store: store)['a'][:terminated]).to be true
  end

  it 'loads consent revocations even if a historical storage TTL has expired' do
    expect(bonds.persist_lifecycle(identity: 'a', state: :revoked, store: store)).to be true
    Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).update(expires_at: '2000-01-01T00:00:00.000Z')
    bonds.reset!
    behavior.reset!
    expect(persistence.hydrate_all(store: store)).to be true
    expect(bonds.blocked?(identity: 'a')).to be true
    expect(bonds.bond_state(identity: 'a')).to eq(:revoked)
    expect(behavior.all_for(identity: 'a')).to be_empty
    expect(bonds.entry(identity: 'a:b')).not_to be_nil
  end
end
