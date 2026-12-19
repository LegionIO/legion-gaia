# frozen_string_literal: true

require 'spec_helper'
require 'sequel/extensions/migration'

RSpec.describe Legion::Gaia::Mind::Store do
  subject(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: 'agent-a') }

  let(:db) { Sequel.sqlite }
  let(:person) { 'reader-a' }

  before { Sequel::TimestampMigrator.new(db, Legion::Gaia::Mind::Store.migrations_path).run }
  after { db.disconnect }

  def record(owner: person, runtime: store, content: 'For releases, always check rollback first.', **)
    mind = Legion::Gaia::Mind.new(store: runtime)
    result = mind.observe(identity: owner, conversation_id: 'c', exchange_id: 'e', content: content)
    expect(result).to include(recorded: true)
    db[:gaia_minds].where(owner_key: runtime.owner_key(identity: owner))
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
    expect(db[:gaia_installation].count).to eq(1)
  end

  it 'rejects anonymous overrides and invalid installation metadata without changing identities' do
    ['', 'anonymous', 'unknown', 'default', 42].each do |wrong|
      expect { Legion::Gaia::Mind::Store.new(database: db, agent_id: wrong) }.to raise_error(ArgumentError)
    end
    expect(db[:gaia_installation].count).to eq(0)
    db[:gaia_installation].insert(slot: 1, agent_id: '')
    expect { Legion::Gaia::Mind::Store.new(database: db) }.to raise_error(IOError, /installation/)
    expect(db[:gaia_installation].get(:agent_id)).to eq('')
  end

  it 'provides a fresh projection only on request, without persisting it or bypassing a barrier' do
    expect(store.read(identity: person)).to be_nil
    projection = store.read(identity: person, empty: true)
    expect(projection).to include(observations: 0, contexts: [], generation: store.partner_scope(identity: person))
    projection[:observations] = 99
    expect(store.read(identity: person, empty: true)[:observations]).to eq(0)
    expect(db[:gaia_minds].count).to eq(0)

    record
    store.erase!(identity: person)
    db[:gaia_minds].update(snapshot: 'unreadable', pending: true)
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
    expect(db[:gaia_observations].count).to eq(1)
    expect(store.update(identity: person, event: %w[turn two], replay_key: replay_key) { { recorded: true } })
      .to include(recorded: true)
    expect(store.update(identity: person, event: %w[turn two], replay_key: replay_key) { raise 'duplicate write' })
      .to include(reason: :duplicate)
    expect(db[:gaia_observations].count).to eq(3)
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
    expect(db[:gaia_observations].count).to eq(2)
    expect(mind.prepare_next).to be_nil
  end

  it 'rolls back failed provider restoration before suspending that revision' do
    row = record
    before = row.first
    result = store.prepare_next do |state|
      state[:observations] = 99
      row.update(updated_at: 1)
      raise Legion::Gaia::Mind::Store::InvalidSnapshot, 'invalid provider state'
    end
    expect(result).to be_nil
    expect(row.first).to eq(before.merge(pending: false))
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

  it 'preserves driver errors and rolls back application errors when finishing reserved work' do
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
    expect(row.first).to eq(before)
    expect { store.prepare_next { db[:missing_table].count } }.to raise_error(Sequel::DatabaseError)
    expect(row.first).to eq(before)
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
