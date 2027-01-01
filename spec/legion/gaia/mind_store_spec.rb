# frozen_string_literal: true

require 'spec_helper'
require 'sequel/extensions/migration'

RSpec.describe Legion::Gaia::Mind::Store do
  subject(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: 'agent-a') }

  include_context 'a migrated GAIA database'

  let(:person) { 'reader-a' }

  %i[compact pretty].each do |format|
    it "preserves a #{format} owner, project, generation and replay marker across a serializer change" do
      prior_class = Class.new(described_class) do
        define_method(:digest) do |parts:, **|
          Legion::Gaia::KeyEncoding.digest(parts: parts, format: format)
        end
      end
      prior = prior_class.new(database: db, agent_id: 'agent-a')
      input = { identity: person, conversation_id: 'thread', exchange_id: 'turn', project: 'blue',
                content: 'For releases, always check rollback first.' }
      expect(Legion::Gaia::Mind.new(store: prior).observe(**input)).to include(recorded: true)
      expected = prior.read(identity: person)
      rows = Legion::Data::Model::Local::Gaia::Mind.on(database: db).all
      markers = Legion::Data::Model::Local::Gaia::Observation.on(database: db).all
      allow(Legion::JSON).to receive(:dump) { |value| Legion::JSON.pretty_generate(value) }

      restored = described_class.new(database: db, agent_id: 'agent-a')
      expect(restored.owner_key(identity: person)).to eq(prior.owner_key(identity: person))
      expect(restored.digest(parts: %w[project blue])).to eq(prior.digest(parts: %w[project blue]))
      expect(restored.read(identity: person)).to eq(expected)
      expect(Legion::Gaia::Mind.new(store: restored).observe(**input)).to include(recorded: false, reason: :duplicate)
      expect(Legion::Data::Model::Local::Gaia::Mind.on(database: db).all).to eq(rows)
      expect(Legion::Data::Model::Local::Gaia::Observation.on(database: db).all).to eq(markers)
      expect(described_class.new(database: db, agent_id: 'agent-b').read(identity: person)).to be_nil
      expect(Legion::Gaia::Mind.new(store: restored).observe(**input, exchange_id: 'next')).to include(recorded: true)
      expect(restored.read(identity: person)[:observations]).to eq(2)
      expect(restored.erase!(identity: person)).to include(erased: true, durable: true)
      expect(prior.read(identity: person)).to be_nil
    end
  end

  it 'refuses competing physical histories without selecting one or changing either' do
    models = Legion::Data::Model::Local::Gaia::Mind.on(database: db)
    %i[compact pretty].each do |format|
      agent = Legion::Gaia::KeyEncoding.digest(parts: %w[agent agent-a], format: format)
      owner = Legion::Gaia::KeyEncoding.digest(parts: ['person', agent, person], format: format)
      models.insert(agent_key: agent, owner_key: owner, snapshot: '{}', updated_at: Time.now.to_i)
    end
    before = models.all
    expect do
      described_class.new(database: db, agent_id: 'agent-a')
    end.to raise_error(IOError, /conflicting GAIA key encodings/)
    expect(models.all).to eq(before)
  end

  def record(owner: person, runtime: store, content: 'For releases, always check rollback first.', **)
    mind = Legion::Gaia::Mind.new(store: runtime)
    result = mind.observe(identity: owner, conversation_id: 'c', exchange_id: 'e', content: content)
    expect(result).to include(recorded: true)
    Legion::Data::Model::Local::Gaia::Mind.on(database: db).where(owner_key: runtime.owner_key(identity: owner))
  end

  it 'reports SQLite acquisition and total time after the writer transaction closes' do
    writes = []
    allow(store.log).to receive(:debug) do |message = nil, **, &entry|
      line = message || entry.call
      next unless line.include?('action=mind_write')

      expect(db.in_transaction?).to be(false)
      writes << line
    end
    record
    expect(writes).not_to be_empty
    expect(writes).to all(match(/acquire_ms=[0-9.]+ duration_ms=[0-9.]+/))
  end

  it 'retains one automatic installation ID and isolates explicit overrides on a shared database' do
    record
    automatic = Legion::Gaia::Mind::Store.new(database: db)
    expect(automatic.agent_id).not_to eq(store.agent_id)
    expect(automatic.read(identity: person)).to be_nil
    record(runtime: automatic)
    token = automatic.partner_scope(identity: person)
    expect(token).not_to eq(store.partner_scope(identity: person))
    expect(Legion::Gaia::Mind::Store.new(database: db, agent_id: 'agent-b').read(identity: person)).to be_nil

    restarted = Legion::Gaia::Mind::Store.new(database: db)
    expect(restarted.agent_id).to eq(automatic.agent_id)
    expect(restarted.read(identity: person)).to include(generation: token, observations: 1)
    restarted.erase!(identity: person)
    expect(store.read(identity: person)[:observations]).to eq(1)
    expect(Legion::Data::Model::Local::Gaia::Installation.on(database: db).count).to eq(1)
  end

  it 'keeps stores with the same agent and owner independent on two live SQLite connections' do
    second = Sequel.sqlite
    Sequel::TimestampMigrator.new(second, described_class.migrations_path).run
    other = described_class.new(database: second, agent_id: store.agent_id)
    record
    expect(other.read(identity: person)).to be_nil
    expect(other.partner_scope(identity: person)).not_to eq(store.partner_scope(identity: person))
    result = other.update(identity: person, event: ['another']) do |state|
      state[:observations] = 3
      { recorded: true }
    end
    expect(result).to include(recorded: true)
    store.erase!(identity: person)
    expect(other.read(identity: person)).to include(observations: 3)
    expect(other.observed?(identity: person, event: ['another'])).to be(true)
    expect(store.read(identity: person, empty: true)).to be_nil
  ensure
    second&.disconnect
  end

  it 'refuses an unmigrated schedule on another handle before claiming an installation' do
    older = Sequel.sqlite
    Sequel::TimestampMigrator.new(older, described_class.migrations_path, target: 20_261_218_000_001).run
    expect { described_class.new(database: older) }.to raise_error(Sequel::DatabaseError)
    expect(Legion::Data::Model::Local::Gaia::Installation.on(database: older).count).to eq(0)
    Sequel::TimestampMigrator.new(older, described_class.migrations_path).run
    expect(described_class.new(database: older).agent_id).not_to be_empty
  ensure
    older&.disconnect
  end

  it 'rejects anonymous overrides and invalid installation metadata without changing identities' do
    ['', 'anonymous', 'unknown', 'default', 42].each do |wrong|
      expect { Legion::Gaia::Mind::Store.new(database: db, agent_id: wrong) }.to raise_error(ArgumentError)
    end
    expect(Legion::Data::Model::Local::Gaia::Installation.on(database: db).count).to eq(0)
    Legion::Data::Model::Local::Gaia::Installation.on(database: db).insert(slot: 1, agent_id: '')
    expect { Legion::Gaia::Mind::Store.new(database: db) }.to raise_error(IOError, /installation/)
    expect(Legion::Data::Model::Local::Gaia::Installation.on(database: db).get(:agent_id)).to eq('')
  end

  it 'provides a fresh projection only on request, without persisting it or bypassing a barrier' do
    expect(store.read(identity: person)).to be_nil
    projection = store.read(identity: person, empty: true)
    expect(projection).to include(observations: 0, contexts: [], generation: store.partner_scope(identity: person))
    projection[:observations] = 99
    expect(store.read(identity: person, empty: true)[:observations]).to eq(0)
    expect(Legion::Data::Model::Local::Gaia::Mind.on(database: db).count).to eq(0)

    record
    store.erase!(identity: person)
    Legion::Data::Model::Local::Gaia::Mind.on(database: db).update(snapshot: 'unreadable', pending: true)
    expect(store.read(identity: person, empty: true)).to be_nil
    expect(store.partner_scope(identity: person)).to be_nil
    expect(store.update(identity: person) { raise 'blocked write' }).to include(reason: :identity_blocked)
    expect(store.prepare_next { raise 'blocked work' }).to be_nil
  end

  it 'fails closed on wrong scopes, malformed counters and invalid context records' do
    row = record
    state = store.read(identity: person)
    context = state[:contexts].first
    invalid_contexts = [nil, context.merge(pending: 1), context.merge(choices: [nil]),
                        context.merge(agenda: []), context.merge(prepared: [{}]),
                        context.merge(preferences: [{ domain: 'tone', value: 'anything' }]),
                        context.merge(outcomes: [{}]), context.merge(consumed: ['anything'])]
    changes = [{ schema: 2 }, { owner: 'other' }, { generation: 'a' * 64 }, { self: [] },
               { observations: -1 }, { observations: nil }, { created_at: 'unknown' },
               { contexts: [context, context] }, { contexts: {} }]
    changes.concat(invalid_contexts.map { |bad| { contexts: [bad] } })
    changes.each do |change|
      row.update(snapshot: Legion::JSON.dump(state.merge(change)))
      expect { store.read(identity: person, empty: true) }.to raise_error(Legion::Gaia::Mind::Store::InvalidSnapshot)
      expect { store.update(identity: person) { raise 'unexpected mutation' } }
        .to raise_error(Legion::Gaia::Mind::Store::InvalidSnapshot)
    end
  end

  it 'accepts version one history under smaller live limits and rejects oversized snapshots' do
    context = { key: 'global', pending: false, preferences: [], choices: [], outcomes: [], prepared: [], consumed: [] }
    identifiers = Array.new(129) { |index| Digest::SHA256.hexdigest("history-#{index}") }
    contexts = identifiers.first(32).map { |key| context.merge(key: key) }
    store.update(identity: person) do |state|
      state[:contexts] = [context.merge(consumed: identifiers.first(128)), *contexts]
      { recorded: true }
    end
    policy = { context: { max_projects: 1 }, evidence: { max_choices: 1, max_outcomes: 1 } }
    Legion::Settings.with_overlay(gaia: { learning: policy }) do
      restored = store.read(identity: person)
      expect(restored[:contexts].size).to eq(33)
      expect(restored[:contexts].first[:consumed].size).to eq(128)
    end
    expect do
      store.update(identity: person) do |state|
        state[:contexts].first[:consumed] = identifiers
        { recorded: true }
      end
    end.to raise_error(Legion::Gaia::Mind::Store::InvalidUpdate)
    expect do
      store.update(identity: person) do |state|
        state[:contexts] << context.merge(key: identifiers.last)
        { recorded: true }
      end
    end.to raise_error(Legion::Gaia::Mind::Store::InvalidUpdate)
  end

  it 'accepts clause IDs, matched feedback IDs and additive provider data' do
    record(content: 'The rollback check helped.')
    store.update(identity: person, event: %w[feedback receipt]) do |state, token|
      context = state[:contexts].first
      context[:choices] << context[:choices].first.merge(id: token)
      context[:forecast] = { observations: 2 }
      { recorded: true }
    end
    choices = store.read(identity: person)[:contexts].first[:choices]
    expect(choices.map { |entry| entry[:id].length }).to eq([66, 64])
  end

  it 'rolls back the snapshot and all deduplication keys when validation fails' do
    row = record
    before = row.first
    replay_key = 'a' * 64
    expect do
      store.update(identity: person, event: %w[turn two], replay_key: replay_key) do |state|
        state[:owner] = store.owner_key(identity: 'reader-b')
        { recorded: true }
      end
    end.to raise_error(Legion::Gaia::Mind::Store::InvalidUpdate)
    expect(row.first).to eq(before)
    expect(Legion::Data::Model::Local::Gaia::Observation.on(database: db).count).to eq(1)
    expect(store.update(identity: person, event: %w[turn two], replay_key: replay_key) { { recorded: true } })
      .to include(recorded: true)
    expect(store.update(identity: person, event: %w[turn two], replay_key: replay_key) { raise 'duplicate write' })
      .to include(reason: :duplicate)
    expect(Legion::Data::Model::Local::Gaia::Observation.on(database: db).count).to eq(3)
  end

  it 'quarantines corrupt pending state and advances healthy work without logging the data' do
    corrupt = record
    healthy = record(owner: 'reader-b')
    corrupt.update(snapshot: '{"PRIVATE_SENTINEL":', updated_at: 0)
    before = corrupt.first
    expect { store.read(identity: person) }.to raise_error(Legion::Gaia::Mind::Store::InvalidSnapshot) do |error|
      expect(error.message).not_to include('PRIVATE_SENTINEL')
      expect(error.cause).to be_nil
    end
    expect(store).to receive(:handle_exception) do |error, **options|
      expect(error.message).not_to include('PRIVATE_SENTINEL')
      expect(error.cause).to be_nil
      expect(options).to include(operation: 'gaia.mind.quarantine', level: :warn)
    end
    mind = Legion::Gaia::Mind.new(store: store)
    expect(mind.prepare_next).to eq(status: :prepared)
    expect(corrupt.first).to eq(before.merge(pending: false))
    expect(healthy.get(:pending)).to be(false)
    expect(Legion::Data::Model::Local::Gaia::Observation.on(database: db).count).to eq(2)
    expect(mind.prepare_next).to be_nil
  end

  it 'preserves an acknowledged provider write while suspending that revision' do
    row = record
    before = row.first
    result = store.prepare_next do |state|
      state[:observations] = 99
      row.update(updated_at: 1)
      raise Legion::Gaia::Mind::Store::InvalidSnapshot, 'invalid provider state'
    end
    expect(result).to be_nil
    expect(row.first).to eq(before.merge(pending: false, updated_at: 1))
  end

  it 'quarantines invalid executive snapshots and propagates unrelated argument errors' do
    row = record
    mind = Legion::Gaia::Mind.new(store: store)
    state = store.read(identity: person)
    state[:contexts].first[:agenda][:scope] = 'invalid'
    row.update(snapshot: Legion::JSON.dump(state))
    expect(mind.prepare_next).to be_nil
    expect(row.get(:pending)).to be(false)

    pending = record(owner: 'reader-b')
    allow(Legion::Extensions::Agentic::Executive::GoalManagement).to receive(:deliberate)
      .and_raise(ArgumentError, 'unknown keyword')
    expect { mind.prepare_next }.to raise_error(ArgumentError, 'unknown keyword')
    expect(pending.get(:pending)).to be(true)
  end

  it 'distinguishes invalid saved self data from an invalid call to the self provider' do
    row = record
    mind = Legion::Gaia::Mind.new(store: store)
    state = store.read(identity: person)
    row.update(snapshot: Legion::JSON.dump(state.merge(self: { schema_version: -1 })))
    expect { mind.report(identity: person) }.to raise_error(Legion::Gaia::Mind::Store::InvalidSnapshot)

    allow(Legion::Extensions::Agentic::Self).to receive(:session).and_raise(ArgumentError, 'unknown keyword')
    expect { mind.report(identity: person) }.to raise_error(ArgumentError, 'unknown keyword')
  end

  it 'preserves acknowledged application writes while propagating driver errors when finishing reserved work' do
    row = record
    before = row.first
    state = store.read(identity: person)
    error = ArgumentError.new('incorrect argument')
    expect do
      store.finish_work(owner: state[:owner], generation: state[:generation]) do
        row.update(updated_at: 1)
        raise error
      end
    end.to raise_error(ArgumentError) { |raised| expect(raised).to equal(error) }
    acknowledged = before.merge(updated_at: 1)
    expect(row.first).to eq(acknowledged)
    expect do
      store.prepare_next do
        Legion::Data::Model::Local::Gaia::Installation.on(database: db).insert(slot: 1, agent_id: 'duplicate')
      end
    end.to raise_error(Sequel::UniqueConstraintViolation)
    expect(row.first).to eq(acknowledged)
  end

  it 'keeps work pending and rolls back on transient failures' do
    row = record
    before = row.first
    expect do
      store.prepare_next do |state|
        state[:contexts].first[:pending] = false
        raise IOError, 'transient storage failure'
      end
    end.to raise_error(IOError, /transient/)
    expect(row.first).to eq(before)
    expect(Legion::Gaia::Mind.new(store: store).prepare_next).to eq(status: :prepared)
  end
end
