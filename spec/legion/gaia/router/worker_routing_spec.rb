# frozen_string_literal: true

require 'spec_helper'
require 'sequel/extensions/migration'

RSpec.describe Legion::Gaia::Router::WorkerRouting do
  subject(:routing) { described_class.new }

  describe '#register and #resolve' do
    it 'registers and resolves a worker route' do
      routing.register(identity: 'oid-1', worker_id: 'worker-a')
      route = routing.resolve(identity: 'oid-1')
      expect(route[:worker_id]).to eq('worker-a')
      expect(route[:registered_at]).to be_a(Time)
    end

    it 'resolves worker_id directly' do
      routing.register(identity: 'oid-1', worker_id: 'worker-a')
      expect(routing.resolve_worker_id(identity: 'oid-1')).to eq('worker-a')
    end

    it 'returns nil for unknown identity' do
      expect(routing.resolve(identity: 'unknown')).to be_nil
      expect(routing.resolve_worker_id(identity: 'unknown')).to be_nil
    end

    it 'overwrites existing route on re-register' do
      routing.register(identity: 'oid-1', worker_id: 'old')
      routing.register(identity: 'oid-1', worker_id: 'new')
      expect(routing.resolve_worker_id(identity: 'oid-1')).to eq('new')
    end
  end

  describe '#unregister' do
    it 'removes a route' do
      routing.register(identity: 'oid-1', worker_id: 'worker-a')
      routing.unregister(identity: 'oid-1')
      expect(routing.resolve(identity: 'oid-1')).to be_nil
    end
  end

  describe '#registered_identities' do
    it 'returns all registered identities' do
      routing.register(identity: 'a', worker_id: 'w1')
      routing.register(identity: 'b', worker_id: 'w2')
      expect(routing.registered_identities).to contain_exactly('a', 'b')
    end
  end

  describe '#size and #clear!' do
    it 'tracks count and clears' do
      routing.register(identity: 'a', worker_id: 'w1')
      expect(routing.size).to eq(1)
      routing.clear!
      expect(routing.size).to eq(0)
    end

    it 'does not install an in-flight first lookup into a cleared table' do
      worker = double('worker', id: 1, worker_id: 'worker-a')
      allow(routing).to receive(:database_worker) do
        routing.clear!
        worker
      end
      expect(routing.resolve_from_db(identity: 'owner')).to be_nil
      expect(routing.size).to eq(0)
    end

    it 'keeps a later registration when a lookup finishes with another binding' do
      worker = double('worker', id: 1, worker_id: 'worker-a')
      allow(routing).to receive(:database_worker) do
        routing.register(identity: 'owner', worker_id: 'worker-b')
        worker
      end
      expect(routing.resolve_from_db(identity: 'owner')).to be_nil
      expect(routing.resolve_worker_id(identity: 'owner')).to eq('worker-b')
    end
  end

  describe '#worker_allowed?' do
    it 'allows all workers when allowlist is empty' do
      expect(routing.worker_allowed?(worker_id: 'any-worker')).to be true
    end

    context 'with allowlist' do
      subject(:routing) { described_class.new(allowed_worker_ids: %w[w1 w2]) }

      it 'allows listed workers' do
        expect(routing.worker_allowed?(worker_id: 'w1')).to be true
      end

      it 'rejects unlisted workers' do
        expect(routing.worker_allowed?(worker_id: 'w3')).to be false
      end

      it 'rejects registration of unlisted workers' do
        result = routing.register(identity: 'oid-1', worker_id: 'w3')
        expect(result[:registered]).to be false
        expect(result[:reason]).to eq(:not_allowed)
      end
    end
  end

  it 'retains an immutable copy of the allowlist and live registrations' do
    workers = [+'worker-a']
    routes = described_class.new(allowed_worker_ids: workers)
    id = +'worker-a'
    routes.register(identity: 'owner', worker_id: id)
    id.replace('worker-b')
    workers.first.replace('worker-b')
    expect(routes.resolve_worker_id(identity: 'owner')).to eq('worker-a')
    expect(routes.worker_allowed?(worker_id: 'worker-b')).to be(false)
    expect(routes.resolve(identity: 'owner')).to be_frozen
  end

  it 'rejects invalid worker names even without an allowlist' do
    %w[worker.# worker.* worker..one worker.].each do |id|
      expect(routing.register(identity: 'owner', worker_id: id)).to include(registered: false, reason: :not_allowed)
    end
    expect(routing.register(identity: '', worker_id: 'worker-a')).to include(registered: false)
    expect(routing.size).to eq(0)
  end

  describe '#resolve_from_db' do
    let(:workers) { Legion::Data::Model::DigitalWorker }
    let(:owner) { "human:#{'a' * 64}" }

    before(:context) do
      @database = Sequel.sqlite
      original = Sequel::Model.db
      root = Gem.loaded_specs.fetch('legion-data').gem_dir
      Sequel::Migrator.run(@database, File.join(root, 'lib/legion/data/migrations'), target: 24)
      Sequel::Model.db = @database
      require 'legion/data/models/digital_worker'
    ensure
      Sequel::Model.db = original
    end

    around do |example|
      @database.transaction(rollback: :always) { example.run }
    end

    before do
      expect(workers.db).to equal(@database)
      allow(Legion::Settings).to receive(:[]).and_call_original
      allow(Legion::Settings).to receive(:[]).with(:data).and_return(connected: true, models: { loaded: true })
    end

    after(:context) { @database.disconnect }

    def add_worker(worker_id:, identity: owner, state: 'active', tenant: nil, **)
      workers.insert(
        worker_id: worker_id, owner_msid: identity, name: 'same-name', owner_name: 'display-name',
        entra_object_id: "application-#{worker_id}", entra_app_id: "app-#{worker_id}",
        lifecycle_state: state, extension_name: 'sample', tenant_id: tenant
      )
    end

    it 'uses only the exact owner, ignoring application identifiers and display names' do
      add_worker(worker_id: 'w1')
      expect(routing.resolve_from_db(identity: owner)).to eq('w1')
      %w[w1 app-w1 application-w1 same-name display-name].each do |alias_id|
        expect(routing.resolve_from_db(identity: alias_id)).to be_nil
      end
      expect(routing.resolve_from_db(identity: owner.upcase)).to be_nil
    end

    it 'keeps tenant and channel prefixes intact and respects a partition on the worker row' do
      add_worker(worker_id: 'w1', identity: 'person')
      add_worker(worker_id: 'w2', identity: 'teams:first:person', tenant: 'first')
      expect(routing.resolve_from_db(identity: 'teams:first:person', tenant_id: 'first')).to eq('w2')
      expect(routing.resolve_from_db(identity: 'teams:first:person', tenant_id: 'second')).to be_nil
      expect(routing.resolve_from_db(identity: 'teams:first:person')).to be_nil
      expect(routing.resolve_from_db(identity: 'teams:second:person', tenant_id: 'second')).to be_nil
      expect(routing.resolve_from_db(identity: 'slack:first:person', tenant_id: 'first')).to be_nil
    end

    it 'rechecks an active owner binding and drops it on pause, reassignment or disconnect' do
      add_worker(worker_id: 'w1')
      expect(routing.resolve_from_db(identity: owner)).to eq('w1')
      workers.where(worker_id: 'w1').update(lifecycle_state: 'paused')
      expect(routing.resolve_worker_id(identity: owner)).to be_nil
      workers.where(worker_id: 'w1').update(lifecycle_state: 'active')
      expect(routing.resolve_from_db(identity: owner)).to eq('w1')
      workers.where(worker_id: 'w1').update(owner_msid: 'other')
      expect(routing.resolve_worker_id(identity: owner)).to be_nil
      expect(routing.resolve_from_db(identity: 'other')).to eq('w1')
      allow(Legion::Settings).to receive(:[]).with(:data).and_return(connected: false)
      expect(routing.resolve_worker_id(identity: 'other')).to be_nil
      expect(routing.size).to eq(0)
    end

    it 'requires exactly one eligible worker and applies the allowlist before selecting it' do
      add_worker(worker_id: 'w1')
      add_worker(worker_id: 'w2')
      add_worker(worker_id: 'w3', state: 'retired')
      expect(routing.resolve_from_db(identity: owner)).to be_nil
      restricted = described_class.new(allowed_worker_ids: %w[w2 w3])
      expect(restricted.resolve_from_db(identity: owner)).to eq('w2')
      denied = described_class.new(allowed_worker_ids: %w[w3])
      expect(denied.resolve_from_db(identity: owner)).to be_nil
      expect(denied.resolve_worker_id(identity: owner)).to be_nil
    end

    it 'refuses a late reply when the catalog becomes ambiguous, even if it later recovers' do
      add_worker(worker_id: 'w1')
      channels = Legion::Gaia::ChannelRegistry.new
      adapter = Legion::Gaia::Channels::CliAdapter.new
      adapter.start
      channels.register(adapter: adapter)
      bridge = Legion::Gaia::Router::RouterBridge.new(channel_registry: channels, worker_routing: routing)
      bridge.start
      session = Legion::Extensions::Mesh::Helpers::GaiaRouter.session(role: :router)
      token = nil
      expect(session).to receive(:publish_input) do |frame:, **|
        token = frame.fetch(:route_token)
        { success: true }
      end
      input = Legion::Gaia::InputFrame.new(content: 'question', channel_id: :cli, principal_id: owner)
      expect(bridge.route_inbound(input_frame: input)).to include(routed: true)
      reply = { id: 'reply', in_reply_to: input.id, content: 'private', channel_id: :cli,
                route_token: token, worker_id: 'w1', metadata: { identity: owner } }
      add_worker(worker_id: 'w2')
      expect(bridge.route_outbound(payload: reply, session: session)).to include(delivered: false)
      workers.where(worker_id: 'w2').update(lifecycle_state: 'paused')
      expect(routing.resolve_from_db(identity: owner)).to eq('w1')
      expect(bridge.route_outbound(payload: reply, session: session)).to include(delivered: false)
      expect(adapter.last_output).to be_nil
    ensure
      bridge&.stop
    end
  end
end
