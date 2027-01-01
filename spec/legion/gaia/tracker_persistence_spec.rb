# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'sequel/extensions/migration'
require 'legion/apollo/local'
require 'legion/gaia/bond_tracker'

RSpec.describe Legion::Gaia::TrackerPersistence do
  let(:db) { Sequel.sqlite }
  let(:store) { Legion::Apollo::Local }
  let(:bonds) { Legion::Gaia::BondRegistry }
  let(:behavior) { Legion::Gaia::BehavioralSynapse }
  let(:knowledge) { Legion::Data::Model::Local::Apollo::Knowledge.on(database: db) }

  before do
    allow(Legion::Gaia).to receive(:agent_id).and_return('agent-one')
    local_db = db
    stub_const('Legion::Data::Local', Module.new do
      define_singleton_method(:connected?) { |**| true }
      define_singleton_method(:connection) { |**| local_db }
      define_singleton_method(:register_migrations) { |**_| nil }
    end)
    Sequel::Migrator.run(db, Legion::Apollo::Local::MIGRATION_PATH)
    store.start
    described_class.reset!
    bonds.reset!
    behavior.reset!
    Legion::Gaia::ResponseAttribution.reset!
    described_class.register_tracker(name: :bond, tracker: Legion::Gaia::BondTracker,
                                     tags: Legion::Gaia::BondRegistry::TO_APOLLO_TAGS)
    described_class.register_tracker(name: :behavior, tracker: Legion::Gaia::BehavioralSynapse::Tracker.new,
                                     tags: Legion::Gaia::BehavioralSynapse::TO_APOLLO_TAGS)
  end

  after do
    store.reset!
    described_class.reset!
    bonds.reset!
    behavior.reset!
    Legion::Gaia::ResponseAttribution.reset!
    db.disconnect
  end

  def switch_agent(agent_id:, **)
    allow(Legion::Gaia).to receive(:agent_id).and_return(agent_id)
    bonds.reset!
    behavior.reset!
    Legion::Gaia::ResponseAttribution.reset!
    expect(described_class.hydrate_all(store: store)).to be true
  end

  def record_state(directive:, **)
    bonds.register(identity: 'shared', bond: :partner, strength: 0.8)
    behavior.crystallize(identity: 'shared', domain: 'format', directive: directive, origin: 'explicit')
    expect(described_class.flush_all(store: store)).to be true
  end

  def legacy_owner(identity: 'shared')
    "i:#{Digest::SHA256.hexdigest(identity)[0, 62]}"
  end

  def store_legacy(identity: 'shared', family: %w[self-knowledge bond], expired: false)
    result = store.write_entry(content: 'opaque historical payload', tags: family + [legacy_owner(identity: identity)],
                               source_channel: 'gaia', access_scope: 'private',
                               expires_at: expired ? '2000-01-01T00:00:00.000Z' : '9999-12-31T23:59:59.999Z')
    expect(result[:success]).to be(true)
  end

  def after_legacy_probe(&effect)
    owner = legacy_owner
    called = false
    extension = Module.new do
      define_method(:tracker_snapshots) do |**args|
        rows = super(**args)
        next rows unless args[:tags].include?(owner)

        rows.with_extend(Module.new do
          define_method(:empty?) do
            result = super()
            unless called
              called = true
              effect.call
            end
            result
          end
        end)
      end
    end
    selected = knowledge.with_extend(extension)
    allow(Legion::Data::Model::Local::Apollo::Knowledge).to receive(:on).with(database: db).and_return(selected)
  end

  it 'attests an empty known legacy contract on a new store using literal-only bounded reads' do
    queries = []
    logger = double('query observer', info: nil, error: nil, warn: nil)
    allow(logger).to receive(:info) { |query| queries << query }
    db.loggers << logger

    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: true, durable: true, count: 0)

    checks = queries.grep(/#{legacy_owner}/)
    expect(checks.size).to eq(5)
    expect(checks).to all(match(/SELECT 1 AS ['"]?one['"]?.*LIMIT 1/))
    expect(checks).to all(satisfy { |query| !query.include?('content') })
  end

  [%w[self-knowledge bond], %w[self-knowledge behavior], %w[gaia_calibration],
   %w[gaia response-attribution], %w[bond relationship_arc]].each do |family|
    it "retains expired 0.10 #{family.join('/')} rows and refuses complete erasure" do
      store_legacy(family: family, expired: true)
      before = knowledge.all

      expect(described_class.erase_identity_entries(identity: 'shared', store: store))
        .to include(erased: false, durable: false, scoped_erased: true, reason: :legacy_snapshots_present)
      expect(knowledge.all).to eq(before)
    end
  end

  it 'keeps legacy contents opaque while acknowledging only the canonical deletion' do
    store_legacy
    record_state(directive: 'plain')
    expect(bonds.persist_lifecycle(identity: 'shared', state: :revoked, store: store)).to be(true)
    retained = knowledge.tracker_snapshots(tags: [legacy_owner]).all

    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: false, durable: false, scoped_erased: true, count: 2, reason: :legacy_snapshots_present)
    expect(knowledge.tracker_snapshots(tags: [legacy_owner]).all).to eq(retained)
    expect(bonds.blocked?(identity: 'shared')).to be(true)
    expect(described_class.hydrate_all(store: store)).to be(true)
    expect(bonds.blocked?(identity: 'shared')).to be(true)
  end

  it 'does not confuse other owners, unrelated families or a legacy lifecycle barrier with erasable history' do
    store_legacy(identity: 'other')
    store_legacy(family: ['unrelated'])
    store_legacy(family: ['gaia_lifecycle'])
    before = knowledge.all

    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: true, durable: true, count: 0)
    expect(knowledge.all).to eq(before)
  end

  it 'requires the original GAIA private or local source for legacy presence' do
    store_legacy
    knowledge.update(source_channel: 'other')
    before = knowledge.all
    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: true, durable: true, count: 0)
    expect(knowledge.all).to eq(before)

    knowledge.update(source_channel: 'gaia', access_scope: 'local')
    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: false, durable: false, reason: :legacy_snapshots_present)
  end

  it 'does not infer a legacy identity from an arbitrary object or invalid string encoding' do
    alternate_identity = Class.new(String) do
      def to_s = 'other'
    end.new('shared')
    [Object.new, alternate_identity, "\xFF".b.force_encoding(Encoding::UTF_8)].each do |identity|
      expect(store).not_to receive(:delete_gaia_entries)
      expect(described_class.erase_identity_entries(identity: identity, store: store))
        .to include(erased: false, durable: false, reason: :legacy_coverage_unknown)
    end
  end

  it 'keeps malformed historical tag storage unknown without reading its content' do
    store_legacy
    knowledge.update(tags: '{')
    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: false, durable: false)
    expect(knowledge.get(:content)).to eq('opaque historical payload')
  end

  it 'refuses an all-store acknowledgment when the original identity changes during the read' do
    identity = +'shared'
    after_legacy_probe { identity.replace('other') }
    expect(described_class.erase_identity_entries(identity: identity, store: store))
      .to include(erased: false, durable: false, scoped_erased: true, reason: :legacy_coverage_unknown)
  end

  it 'refuses an all-store acknowledgment when the active agent changes during the read' do
    after_legacy_probe { allow(Legion::Gaia).to receive(:agent_id).and_return('agent-two') }
    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: false, durable: false, scoped_erased: true, reason: :legacy_coverage_unknown)
  end

  it 'refuses an all-store acknowledgment when the selected local service stops during the read' do
    after_legacy_probe { allow(store).to receive(:started?).and_return(false) }
    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: false, durable: false, scoped_erased: true, reason: :legacy_coverage_unknown)
  end

  it 'never follows a replaced connection or attests it from the captured older store' do
    replacement = Sequel.sqlite
    after_legacy_probe { allow(Legion::Data::Local).to receive(:connection).and_return(replacement) }
    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: false, durable: false, scoped_erased: true, reason: :legacy_coverage_unknown)
    expect(replacement.tables).to be_empty
  ensure
    allow(Legion::Data::Local).to receive(:connection).and_return(db)
    replacement&.disconnect
  end

  it 'preserves the scoped receipt and rolls back a failed legacy read transaction without publishing details' do
    store_legacy(identity: 'other')
    before = knowledge.all
    after_legacy_probe do
      knowledge.update(content: 'uncommitted fixture change')
      raise IOError, 'private fixture content must not reach diagnostics'
    end
    expect(described_class).to receive(:handle_exception) do |error, **|
      expect(error.message).not_to include('private fixture')
      expect(error.cause).to be_nil
    end

    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: false, durable: false, scoped_erased: true, count: 0, reason: :legacy_coverage_unknown)
    expect(knowledge.all).to eq(before)
  end

  it 'rechecks a writer admitted during the presence queries before acknowledging erasure' do
    release = writer = nil
    entered = Queue.new
    release = Queue.new
    bonds.register(identity: 'shared', bond: :partner)
    allow(store).to receive(:write_entry).and_wrap_original do |method, **args|
      entered << true
      raise 'writer fixture timed out' unless release.pop(timeout: 5)

      method.call(**args)
    end
    after_legacy_probe do
      writer = Thread.new { described_class.flush_tracker(tracker: Legion::Gaia::BondTracker, store: store) }
      expect(entered.pop(timeout: 3)).to be(true)
    end

    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: false, durable: false, scoped_erased: true, reason: :snapshot_in_flight)
    release << true
    expect(writer.join(3)&.value).to be(true)
  ensure
    release << true if release
    writer&.join(3)
  end

  it 'reads verified historical owner encodings without rewriting snapshots or importing another agent' do
    bonds.register(identity: 'shared', bond: :partner, strength: 0.8)
    behavior.crystallize(identity: 'shared', domain: 'format', directive: 'plain', origin: 'explicit')
    owner = "i:#{Legion::Gaia::KeyEncoding.digest(parts: %w[agent-one shared], format: :pretty)[0, 62]}"
    [*bonds.to_apollo_entries, *behavior.to_apollo_entries].each do |entry|
      content = Legion::JSON.load(entry[:content]).merge(identity_key: owner)
      tags = entry[:tags].reject { |tag| tag.start_with?('i:') } + [owner]
      expect(store.write_entry(**entry, content: Legion::JSON.dump(content), tags: tags)[:success]).to be(true)
    end
    rows = Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).all
    switch_agent(agent_id: 'agent-one')
    expect(bonds.partner?(identity: 'shared')).to be(true)
    expect(behavior.for(identity: 'shared', domain: 'format')[:directive]).to eq('plain')
    expect(Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).all).to eq(rows)
    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: false, durable: false, reason: :historical_key_encoding)
    expect(Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).all).to eq(rows)
    switch_agent(agent_id: 'agent-two')
    expect(bonds.partner?(identity: 'shared')).to be(false)
    expect(behavior.all_for(identity: 'shared')).to be_empty
  end

  def during_bond_write
    entered = Queue.new
    resume = Queue.new
    bonds.register(identity: 'shared', bond: :partner, strength: 0.7)
    allow(store).to receive(:write_entry).and_wrap_original do |original, **args|
      if args[:tags].include?('bond')
        entered << true
        raise 'bond write was never released' unless resume.pop(timeout: 5)
      end
      original.call(**args)
    end
    writer = Thread.new { described_class.flush_tracker(tracker: Legion::Gaia::BondTracker, store: store) }
    begin
      expect(entered.pop(timeout: 2)).to be(true)
      yield
    ensure
      resume << true
      writer.join
      allow(store).to receive(:write_entry).and_call_original
    end
    writer.value
  end

  it 'lets the same owner update and persist independent state while a bond snapshot is in flight' do
    written = during_bond_write do
      bonds.reinforce(identity: 'shared')
      behavior.crystallize(identity: 'shared', domain: 'format', directive: 'plain', origin: 'explicit')
      expect(described_class.flush_dirty(store: store)).to be(false)
      expect(bonds.dirty?).to be(true)
      expect(behavior.dirty?).to be(false)
      expect(described_class.last_flush_at).to be_nil
    end
    expect(written).to be(true)
    expect(bonds.dirty?).to be(true)
    expect(described_class.flush_dirty(store: store)).to be(true)
    switch_agent(agent_id: 'agent-one')
    expect(bonds.entry(identity: 'shared')[:reinforcement_count]).to eq(1)
    expect(behavior.for(identity: 'shared', domain: 'format')[:directive]).to eq('plain')
  end

  it 'defers erasure acknowledgement until a previously admitted write can no longer restore a row' do
    written = during_bond_write do
      expect(bonds.persist_lifecycle(identity: 'shared', state: :revoked, store: store)).to be(true)
      expect(described_class.erase_identity_entries(identity: 'shared', store: store))
        .to include(erased: false, durable: false, reason: :snapshot_in_flight)
    end
    expect(written).to be(false)
    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: true, durable: true, count: 1)
    switch_agent(agent_id: 'agent-one')
    expect(bonds.blocked?(identity: 'shared')).to be(true)
    expect(described_class.entries_for(store: store, tags: bonds::TO_APOLLO_TAGS)).to be_empty
  end

  it 'keeps the same human independent on two agents in one SQLite database, including identical bond snapshots' do
    allow(Time).to receive(:now).and_return(Time.utc(2026, 1, 1))
    expect(store).not_to receive(:query_by_tags)
    owner = described_class.identity_tag(identity: 'shared')
    record_state(directive: 'plain')
    switch_agent(agent_id: 'agent-two')
    expect(described_class.identity_tag(identity: 'shared')).not_to eq(owner)
    expect(bonds.partner?(identity: 'shared')).to be false
    expect(behavior.all_for(identity: 'shared')).to be_empty
    record_state(directive: 'markdown')
    expect(Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).count).to eq(4)

    switch_agent(agent_id: 'agent-one')
    expect(bonds.partner?(identity: 'shared')).to be true
    expect(behavior.all_for(identity: 'shared').map { |entry| entry[:directive] }).to eq(['plain'])
    switch_agent(agent_id: 'agent-two')
    expect(bonds.partner?(identity: 'shared')).to be true
    expect(behavior.all_for(identity: 'shared').map { |entry| entry[:directive] }).to eq(['markdown'])
  end

  it 'isolates erasure and durable revocation from a different agent and unrelated JSON that names the same person' do
    public_record = store.ingest(content: Legion::JSON.dump({ identity: 'shared', info: 'ordinary fact' }))
    expect(public_record[:success]).to be true
    record_state(directive: 'plain')
    switch_agent(agent_id: 'agent-two')
    record_state(directive: 'markdown')
    expect(bonds.persist_lifecycle(identity: 'shared', state: :revoked, store: store)).to be true
    expect(described_class.erase_identity_entries(identity: 'shared', store: store))
      .to include(erased: true, durable: true, count: 2)
    expect(Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).where(id: public_record[:id]).count).to eq(1)
    switch_agent(agent_id: 'agent-one')
    expect(bonds.blocked?(identity: 'shared')).to be false
    expect(bonds.partner?(identity: 'shared')).to be true
    expect(behavior.all_for(identity: 'shared').first[:directive]).to eq('plain')
    switch_agent(agent_id: 'agent-two')
    expect(bonds.blocked?(identity: 'shared')).to be true
    expect(behavior.all_for(identity: 'shared')).to be_empty
  end

  it 'erases only the requested owner’s Self relationship arc and preserves the lifecycle barrier' do
    tags = %w[bond relationship_arc]
    %w[first second].each do |person|
      entry = described_class.snapshot_entry(identity: person, payload: { milestones: [person] }, tags: tags)
      expect(described_class.write_entry(entry: entry, store: store)).to be(true)
    end
    expect(bonds.persist_lifecycle(identity: 'first', state: :revoked, store: store)).to be(true)
    expect(described_class.erase_identity_entries(identity: 'first', store: store))
      .to include(erased: true, durable: true, count: 1)
    remaining = described_class.entries_for(store: store, tags: tags)
    expect(remaining.map { |row| Legion::JSON.load(row[:content])[:identity] }).to eq(['second'])
    switch_agent(agent_id: 'agent-one')
    expect(bonds.blocked?(identity: 'first')).to be(true)
  end

  it 'never imports an agentless snapshot or reassigns a previously captured snapshot to a new agent' do
    record_state(directive: 'plain')
    stale = bonds.to_apollo_entries.fetch(0)
    row = described_class.entries_for(store: store, tags: Legion::Gaia::BondRegistry::TO_APOLLO_TAGS).fetch(0)
    tags = Legion::JSON.load(row[:tags]).reject { |tag| tag.start_with?('a:') }
    Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).where(id: row[:id]).update(tags: Legion::JSON.dump(tags))
    switch_agent(agent_id: 'agent-one')
    expect(bonds.partner?(identity: 'shared')).to be false
    switch_agent(agent_id: 'agent-two')
    expect { described_class.write_entry(entry: stale, store: store) }.to raise_error(IOError, /scope|agent/)
  end

  it 'respects an unscoped revocation without importing a legacy identity or replaying its erasure' do
    key = "i:#{Digest::SHA256.hexdigest('Alice')[0, 62]}"
    payload = Legion::JSON.dump({ identity: 'Alice', identity_key: key, state: 'terminating' })
    result = store.write_entry(tags: ['gaia_lifecycle', key], source_channel: 'gaia', access_scope: 'private',
                               content: payload)
    expect(result[:success]).to be true
    Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).update(expires_at: '2000-01-01T00:00:00.000Z')
    switch_agent(agent_id: 'agent-one')
    expect(bonds.blocked?(identity: 'Alice')).to be true
    expect(bonds.blocked?(identity: 'alice')).to be false
    expect(bonds.lifecycle_identities).to be_empty
    expect(Legion::Gaia::DeathProtocol.resume_pending(store: store)).to be_empty
    switch_agent(agent_id: 'agent-two')
    expect(bonds.blocked?(identity: 'Alice')).to be true
    expect(bonds.entry(identity: 'Alice')).to be_nil
    expect(Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).select_map(:content)).to eq([payload])
  end

  it 'refuses to hydrate a corrupt lifecycle record rather than silently dropping a revocation' do
    expect(bonds.persist_lifecycle(identity: 'shared', state: :revoked, store: store)).to be true
    row = Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).first
    payload = Legion::JSON.load(row[:content]).merge(identity: 'other')
    Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).where(id: row[:id]).update(content: Legion::JSON.dump(payload))
    bonds.reset!
    expect(described_class.hydrate_all(store: store)).to be false
    expect(bonds.blocked?(identity: 'shared')).to be true
  end

  it 'does not write or load private snapshots on a local store without an agent namespace' do
    allow(Legion::Gaia).to receive(:agent_id).and_return(nil)
    bonds.register(identity: 'alice', bond: :partner, strength: 0.8)
    expect(described_class.flush_all(store: store)).to be false
    expect(described_class.hydrate_all(store: store)).to be false
    expect(Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).count).to eq(0)
  end

  it 'does not rehydrate another agents receipt or share duplicate advisory identifiers across agents' do
    journal = Legion::Gaia::ResponseAttribution
    described_class.register_tracker(name: :responses, tracker: journal, tags: %w[gaia response-attribution])
    expect(journal.register_advisory(identity: 'same', conversation_id: 'same', advisory_id: 'same',
                                     selected: { adjustment_ids: ['adj'] })[:registered]).to be true
    receipt = journal.record_applied(advisory_id: 'same', identity: 'same', store: store,
                                     applied: { delivery_status: 'returned', adjustment_ids: ['adj'] })
    expect(receipt[:durable]).to be true
    switch_agent(agent_id: 'agent-two')
    expect(journal.status_for(identity: 'same')[:pending]).to eq(0)
    expect(journal.register_advisory(identity: 'same', conversation_id: 'same', advisory_id: 'same',
                                     selected: { adjustment_ids: ['adj'] })[:registered]).to be true
    expect(described_class.flush_all(store: store)).to be true
    switch_agent(agent_id: 'agent-one')
    expect(journal.status_for(identity: 'same')[:pending]).to eq(1)
  end

  it 'persists every live identity and behavior domain without tag-key collisions' do
    %w[Alice alice a:b].each do |identity|
      bonds.register(identity: identity, bond: :partner, strength: 0.7, origin: :earned)
      %w[tone brevity].each do |domain|
        behavior.crystallize(identity: identity, domain: domain, directive: "#{identity} #{domain}", origin: 'explicit')
      end
    end
    expect(described_class.flush_all(store: store)).to be true
    bonds.reinforce(identity: 'Alice')
    behavior.record_outcome(id: behavior.for(identity: 'Alice', domain: 'tone')[:id], identity: 'Alice',
                            outcome: :failure)
    expect(described_class.flush_dirty(store: store)).to be true
    current = bonds.entry(identity: 'Alice')
    bonds.reset!
    behavior.reset!
    expect(described_class.hydrate_all(store: store)).to be true
    expect(bonds.entry(identity: 'Alice')).to include(current.slice(:strength, :origin, :reinforcement_count))
    expect(bonds.entry(identity: 'Alice')[:since]).to be_within(1).of(current[:since])
    expect(bonds.entry(identity: 'alice')[:reinforcement_count]).to eq(0)
    expect(behavior.for(identity: 'Alice', domain: 'tone')[:confidence]).to be_within(0.001).of(0.65)
    expect(behavior.for(identity: 'alice', domain: 'tone')[:confidence]).to be_within(0.001).of(0.7)
    expect(behavior.all_for(identity: 'a:b').map do |entry|
      entry[:directive]
    end).to contain_exactly('a:b tone', 'a:b brevity')
  end

  it 'retains dirty state after a failed write and still flushes later trackers' do
    bonds.register(identity: 'alice', bond: :partner, strength: 0.8)
    behavior.crystallize(identity: 'alice', domain: 'tone', directive: 'warm')
    allow(store).to receive(:write_entry).and_wrap_original do |method, **kwargs|
      kwargs[:tags].include?('bond') ? { success: false } : method.call(**kwargs)
    end
    expect(described_class.flush_all(store: store)).to be false
    expect(bonds.dirty?).to be true
    expect(behavior.dirty?).to be false
    behavior.reset!
    behavior.from_apollo(store: store)
    expect(behavior.for(identity: 'alice', domain: 'tone')[:directive]).to eq('warm')
    expect(described_class.last_flush_at).to be_nil
    allow(store).to receive(:write_entry).and_call_original
    expect(described_class.flush_dirty(store: store)).to be true
    expect(bonds.dirty?).to be false
  end

  it 'preserves an update made while an older snapshot is being acknowledged' do
    bonds.register(identity: 'alice', bond: :partner, strength: 0.7)
    changed = false
    allow(store).to receive(:write_entry).and_wrap_original do |method, **kwargs|
      result = method.call(**kwargs)
      unless changed
        changed = true
        bonds.reinforce(identity: 'alice')
      end
      result
    end
    expect(described_class.flush_tracker(tracker: Legion::Gaia::BondTracker, store: store)).to be true
    expect(bonds.dirty?).to be true
    expect(described_class.flush_tracker(tracker: Legion::Gaia::BondTracker, store: store)).to be true
    bonds.reset!
    bonds.from_apollo(store: store)
    expect(bonds.entry(identity: 'alice')[:reinforcement_count]).to eq(1)
  end

  it 'reports the storage exception without acknowledging the failed write' do
    bonds.register(identity: 'alice', bond: :partner, strength: 0.8)
    allow(store).to receive(:write_entry).and_raise(IOError, 'private tracker payload')
    expect(described_class).to receive(:handle_exception) do |error, level:, operation:, **|
      expect(error).to be_a(IOError)
      expect(error.message).to eq('private tracker payload')
      expect(error.backtrace).not_to be_empty
      expect(level).to eq(:warn)
      expect(operation).to eq('gaia.tracker_persistence.flush_tracker')
    end

    expect(described_class.flush_dirty(store: store)).to be false
    expect(bonds.dirty?).to be true
  end

  it 'propagates a tracker implementation error instead of misreporting a failed storage operation' do
    bonds.register(identity: 'alice', bond: :partner)
    allow(store).to receive(:write_entry).and_raise(NoMethodError, 'missing implementation')
    expect { described_class.flush_dirty(store: store) }.to raise_error(NoMethodError, 'missing implementation')
    expect(bonds.dirty?).to be true
  end

  it 'does not treat an unknown write response as durable success' do
    bonds.register(identity: 'alice', bond: :partner)
    allow(store).to receive(:write_entry).and_return({})
    expect(described_class.flush_tracker(tracker: Legion::Gaia::BondTracker, store: store)).to be false
    expect(bonds.dirty?).to be true
  end

  it 'never falls back to shared storage when local persistence is unavailable' do
    bonds.register(identity: 'alice', bond: :partner)
    expect(described_class.flush_all(store: nil)).to be false
    expect(bonds.dirty?).to be true
    expect(Legion::Data::Model::Local::Apollo::Knowledge.on(database: db).count).to eq(0)
  end

  it 'fails closed without storage and immediately retries once local storage appears' do
    expect(described_class.hydrate_all(store: nil)).to be false
    expect(bonds.blocked?(identity: 'alice')).to be true
    expect(described_class.hydration_due?).to be true
    expect(described_class.hydrate_all(store: store)).to be true
    expect(bonds.blocked?(identity: 'alice')).to be false
    expect(described_class.hydration_due?).to be false
  end

  it 'bounds retries after a real storage read failure' do
    now = Time.utc(2026, 1, 1)
    allow(Time).to receive(:now).and_return(now)
    unavailable = double('unavailable local store', gaia_entries: { success: false })
    expect(described_class.hydrate_all(store: unavailable)).to be false
    expect(bonds.lifecycle_ready?).to be false
    expect(described_class.hydration_due?).to be false
    allow(Time).to receive(:now).and_return(now + Legion::Settings[:gaia][:persistence][:flush_interval])
    expect(described_class.hydration_due?).to be true
  end
end
