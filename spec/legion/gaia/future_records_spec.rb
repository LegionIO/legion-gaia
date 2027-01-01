# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Inert future GAIA release records' do
  include_context 'a migrated GAIA database'

  let(:person) { 'reader-a' }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: 'agent-a') }
  let(:implementation) { 'b' * 64 }
  let(:measurement) do
    { id: 'a' * 64, task: 'release_review', focus: 'upgrade', method: implementation, success: true,
      source: 'verified', at: 1.25, reference: 'c' * 64, approval: 'd' * 64, v: 2, provider: 'fixture.native',
      implementation:, input: 'e' * 64, occurrence: 'f' * 64, observation: '1' * 64,
      consumption: '2' * 64, assessment: '3' * 64 }
  end
  let(:preparation) do
    { goal_id: '4' * 64, revision: 1, task: 'release_review', focus: 'upgrade',
      question: 'Which reader preserves this?',
      first_check: 'Read a retained record.', evidence_count: 1, attempts: 1, successes: 1, status: 'prepared',
      method: implementation, v: 2, provider: 'fixture.native', implementation: }
  end

  def save_future(measured: measurement, prepared: preparation)
    store.update(identity: person, event: ['future-record-fixture']) do |state|
      state[:contexts] = [{ key: 'global', pending: false, preferences: [], choices: [], outcomes: [], consumed: [],
                            prepared: [prepared], release_measurements: [measured] }]
      { recorded: true }
    end
  end

  it 'round trips exact future fields through unrelated mutation and reopen without useful preparation output' do
    expect(save_future).to include(recorded: true)
    before = store.read(identity: person)[:contexts].first
    exact = Legion::JSON.dump(before.slice(:prepared, :release_measurements))
    store.update(identity: person, event: ['unrelated']) do |state|
      state[:contexts].first[:pending] = true
      { recorded: true }
    end
    reopened = Legion::Gaia::Mind::Store.new(database: db, agent_id: store.agent_id)
    restored = reopened.read(identity: person)[:contexts].first
    expect(Legion::JSON.dump(restored.slice(:prepared, :release_measurements))).to eq(exact)
    report = Legion::Gaia::Mind.new(store: reopened).report(identity: person)
    expect(report[:preparations]).to be_empty
    expect(reopened.read(identity: person)[:contexts].first[:prepared]).to eq([preparation])
  end

  it 'never opens a source or produces a legacy preparation from a future record' do
    expect(Legion::Extensions::Knowledge::Helpers::ApprovedSources).not_to receive(:current_revisions)
    expect(Legion::Gaia::Mind::ReleaseCheck.eligible(records: [measurement], store:, scope: 'scope')).to eq([])
    expect(Legion::Gaia::Mind::Preparation).not_to receive(:build)
    expect(Legion::Gaia::Mind::Preparation.verified_item(
             context: { prepared: [preparation] }, decision: { goal: { id: preparation[:goal_id] }, reason: :needed }
           )).to be_nil
  end

  it 'keeps every future receipt and refuses a capacity overrun before changing any context field' do
    protected_rows = Array.new(Legion::Gaia::Settings::MIND_RECORD_LIMIT) do |index|
      measurement.merge(id: Digest::SHA256.hexdigest("future-#{index}"))
    end
    context = { release_measurements: protected_rows, prepared: [preparation], pending: false,
                pending_release_check: { retained: true }, goal_operation: { status: 'running' } }
    before = Legion::JSON.dump(context)
    receiver = Object.new.extend(Legion::Gaia::Mind::ReleaseCheck)
    fresh = measurement.except(:v, :provider, :implementation, :input, :occurrence, :observation,
                               :consumption, :assessment).merge(id: '9' * 64, method: 'contract_diff')
    expect(receiver.send(:commit_measurements, context, [fresh])).to be_nil
    expect(Legion::JSON.dump(context)).to eq(before)
    expect(context[:release_measurements]).to eq(protected_rows)
  end

  it 'retains future preparations through ordinary legacy outcome bookkeeping' do
    save_future
    store.update(identity: person) do |state|
      profile = Legion::Gaia::Mind::Experience.new(store:, state:, key: 'global')
      profile.agenda.record_outcome(event: { id: '8' * 64, task: 'release_review', focus: 'upgrade',
                                             method: 'contract_diff', success: true, source: 'verified', at: 2.0 })
      { recorded: true }
    end
    expect(store.read(identity: person)[:contexts].first[:prepared]).to eq([preparation])
  end

  it 'rejects unknown versions, extra fields and method/implementation mismatch atomically' do
    [measurement.merge(v: 3), measurement.merge(status: 'passed'),
     measurement.merge(method: 'display-label')].each do |row|
      expect { save_future(measured: row) }.to raise_error(Legion::Gaia::Mind::Store::InvalidUpdate)
      expect(store.read(identity: person)).to be_nil
    end
    expect { save_future(prepared: preparation.merge(method: 'display-label')) }
      .to raise_error(Legion::Gaia::Mind::Store::InvalidUpdate)
    expect(store.read(identity: person)).to be_nil
  end
end
