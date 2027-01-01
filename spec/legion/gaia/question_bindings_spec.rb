# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Inert retained-question bindings' do
  include_context 'a migrated GAIA database'

  let(:person) { 'reader-a' }
  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: 'agent-a') }
  let(:source) do
    { kind: 'wonder', wonder_id: '6b043c86-ad2a-4124-9776-d7025537ab18', domain: 'mechanisms', source_trace_ids: [] }
  end
  let(:question) { 'Which condition changes this?' }
  let(:request) do
    { project_ref: 'project-1', request_ref: 'request-1', request_revision: 2, request_digest: 'a' * 64,
      goal_id: 'b' * 64, goal_revision: 1, purpose_revision: 'c' * 64, implementation: 'd' * 64, input_digest: 'e' * 64,
      invocation_ref: 101, native_idempotency_key: 'f' * 64, native_task_id: 7,
      entry_binding: { chain_id: 3, chain_name: 'fixture.construct.v1', root_function_id: 17, scope_kind: 'project',
                       scope_ref: 'project-1', tenant_id: 'tenant-a', request_revision: 2,
                       request_digest: 'a' * 64, graph_revision: '1' * 64 },
      result_ref: 'result-1', result_digest: '2' * 64 }
  end
  let(:offer) do
    { provider_key: 'fixture.offer', source: { gem: 'lex-fixture', version: '1.0.0', revision: nil, digest: '3' * 64 },
      catalog_revision: '4' * 64 }
  end
  let(:reference) { { reference: "preparation:0123456789abcdef:#{'5' * 64}", sha256: '6' * 64 } }
  let(:composition) do
    { success: true, count: 1, reason: 'suggested', suggestions: [
      { schema_version: 1,
        definition: { name: 'fixture.proposal', version: 1, active: false, relationships: [
          { trigger: { extension: 'lex-first', runner: 'source', function: 'read' },
            action: { extension: 'lex-second', runner: 'target', function: 'check' }, active: false,
            conditions: nil, transformation: '$.results', engine: 'jsonpath', delay: 0, allow_new_chains: false }
        ] },
        source_vector: [{ subject_key: '1' * 64, source_digest: '3' * 64 },
                        { subject_key: '2' * 64, source_digest: '4' * 64 }], evidence_refs: [reference],
        counterexample: { source_ref: reference, changed_dimension: 'units', expected: 'incompatible',
                          proof_refs: [reference] },
        origination: { kind: 'deterministic_contract_join', inventory_revision: '7' * 64,
                       evidence_refs: [reference], pairing_supplied: false, mapping_supplied: false } }
    ] }
  end

  def save(**bindings)
    store.update(identity: person) do |state|
      retained = { source:, question:, score: 0.62, captured_event: '8' * 64,
                   revision: store.digest(parts: ['retained_question', source, question]) }.merge(bindings)
      state[:contexts] = [{ key: 'global', pending: false, preferences: [], choices: [], outcomes: [], consumed: [],
                            prepared: [], retained_questions: [retained] }]
      { recorded: true }
    end
  end

  def row(runtime: store)
    runtime.read(identity: person)[:contexts].first[:retained_questions].first
  end

  it 'preserves exact request/offer/composition bytes through source-use mutation and reopen without dispatch' do
    expect(Legion::LLM).not_to receive(:chat)
    expect(Legion::LLM).not_to receive(:structured)
    expect(save(request:, offer:, composition:)).to include(recorded: true)
    before = row
    original = Legion::JSON.dump(before.slice(:request, :offer, :composition))
    store.update(identity: person, event: ['source-use-fixture']) do |state, token|
      current = state[:contexts].first[:retained_questions].first
      current[:considered_revision] = '9' * 64
      current[:last_use] =
        { revision: '9' * 64, consumer: 'memory_audit', trace_ids: ['selected-ref'], event_id: token }
      { recorded: true }
    end
    reopened = Legion::Gaia::Mind::Store.new(database: db, agent_id: store.agent_id)
    expect(Legion::JSON.dump(row(runtime: reopened).slice(:request, :offer, :composition))).to eq(original)
    expect(row(runtime: reopened).values_at(:source, :question,
                                            :revision)).to eq(before.values_at(:source, :question, :revision))
  end

  it 'keeps absent bindings valid and accepts the original opaque invocation reference form' do
    save
    expect(row).not_to have_key(:request)
    expect(save(request: request.merge(invocation_ref: 'native-invocation-reference'))).to include(recorded: true)
    expect(row[:request][:invocation_ref]).to eq('native-invocation-reference')
  end

  it 'rejects partial result pairs, routing/status additions and invalid original request fields atomically' do
    save
    before = store.read(identity: person)
    invalid = [request.except(:result_digest), request.merge(status: 'completed'), request.merge(destination: 'other'),
               request.merge(request_revision: 0), request.merge(invocation_ref: 0),
               request.except(:native_idempotency_key), request.merge(result_ref: 'x' * 257)]
    invalid.each do |value|
      expect { save(request: value) }.to raise_error(Legion::Gaia::Mind::Store::InvalidUpdate)
      expect(store.read(identity: person)).to eq(before)
    end
  end

  it 'rejects unknown descriptor digests and extra offer fields without altering the question' do
    save
    before = store.read(identity: person)
    [offer.merge(source: offer[:source].merge(digest: nil)), offer.merge(status: 'available'),
     offer.merge(catalog_revision: 'unknown')].each do |value|
      expect { save(offer: value) }.to raise_error(Legion::Gaia::Mind::Store::InvalidUpdate)
      expect(store.read(identity: person)).to eq(before)
    end
  end

  it 'rejects malformed, deep, oversized or non-plain typed results without invoking a parser or producer' do
    save
    before = store.read(identity: person)
    bad_version = composition.merge(suggestions: [composition[:suggestions].first.merge(schema_version: 2)])
    reversed = composition.merge(suggestions: [composition[:suggestions].first.merge(
      source_vector: composition[:suggestions].first[:source_vector].reverse
    )])
    deep = 'leaf'
    13.times { deep = [deep] }
    [composition.merge(extra: true), bad_version, reversed, composition.merge(reason: deep),
     composition.merge(reason: 'x' * 131_073),
     composition.merge(reason: Object.new)].each do |value|
      expect { save(composition: value) }.to raise_error(Legion::Gaia::Mind::Store::InvalidUpdate)
      expect(store.read(identity: person)).to eq(before)
    end
  end
end
