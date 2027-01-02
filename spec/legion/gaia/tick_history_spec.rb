# frozen_string_literal: true

RSpec.describe Legion::Gaia::TickHistory do
  subject(:history) { described_class.new }

  it 'exposes scheduled, unavailable and budget-skipped work without inventing successful events' do
    result = {
      phases_scheduled: %i[memory_retrieval prediction_engine global_workspace metacognition],
      phases_skipped: [:metacognition],
      results: { memory_retrieval: { success: false, error: :store_failed }, prediction_engine: {} }
    }
    history.record(tick_result: result, identity: 'alice', conversation_id: 'c1', exchange_id: 'e1')
    events = history.recent.to_h { |entry| [entry[:phase], entry] }
    expect(events['memory_retrieval']).to include(status: :failed, meaningful: false)
    expect(events['prediction_engine']).to include(status: :skipped, meaningful: false)
    expect(events['global_workspace']).to include(status: :unavailable, reason: :missing_phase_result)
    expect(events['metacognition']).to include(status: :budget_skipped, reason: :tick_budget_exhausted)
  end

  it 'preserves multi-provider failures instead of dropping array-shaped phase results' do
    history.record(tick_result: { results: { partner_reflection: [{ partner_bond: { stage: :established } },
                                                                  { success: false, error: :storage_unavailable }] } })
    event = history.recent.first
    expect(event).to include(status: :failed, meaningful: false)
    expect(event[:handlers].map { |handler| handler[:status] }).to eq(%i[completed failed])
  end

  it 'exposes only an owner-scoped structural question-retention receipt on the WMI event' do
    revision = 'a' * 64
    result = {
      results: { working_memory_integration: { status: :completed, meaningful: true, top_wonders: ['private'] } },
      individuality: {
        question_retention_receipt: {
          candidates: 1,
          outcomes: [{ retained: true, reason: :captured,
                       opaque_question_id: '6b043c86-ad2a-4124-9776-d7025537ab18', source_revision: revision,
                       question: 'private', source_trace_ids: ['private-trace'] }]
        }
      }
    }
    history.record(tick_result: result, identity: 'alice', conversation_id: 'c1')

    event = history.recent(identity: 'alice', conversation_id: 'c1').first
    expect(event).to include(
      question_retention: {
        candidates: 1,
        outcomes: [{ retained: true, reason: 'captured',
                     opaque_question_id: '6b043c86-ad2a-4124-9776-d7025537ab18', source_revision: revision }]
      }
    )
    expect(Legion::JSON.dump(event)).not_to include('private')
    expect(history.recent(identity: 'bob')).to be_empty
  end

  it 'filters interleaved human/conversation events without including another owner' do
    history.record(tick_result: { results: { sensory_processing: { filtered: [{ value: 'one' }], elapsed_ms: 1.5 } } },
                   identity: 'alice', conversation_id: 'a1')
    history.record(tick_result: { results: { sensory_processing: { filtered: [{ value: 'two' }] } } }, identity: 'bob',
                   conversation_id: 'b1')
    history.record(tick_result: { results: { memory_retrieval: { traces: [], status: :skipped } } }, identity: 'alice',
                   conversation_id: 'a2')
    events = history.recent(identity: 'alice', conversation_id: 'a1')
    expect(events.map { |entry| entry[:phase] }).to eq(['sensory_processing'])
    expect(events.first).to include(identity: 'alice', conversation_id: 'a1', duration_ms: 1.5)
  end

  it 'does not let callers mutate the retained event or its nested handler statuses' do
    history.record(tick_result: { results: { phase: [{ useful: true }, { status: :unavailable }] } })
    snapshot = history.recent.first
    snapshot[:status] = :completed
    expect { snapshot[:handlers].first[:status] = :completed }.to raise_error(FrozenError)
    expect(history.recent.first[:status]).to eq(:partial)
  end

  it 'keeps the newest bounded history in insertion order' do
    capacity = Legion::Settings[:gaia][:tick][:history_capacity]
    (capacity + 5).times do |index|
      history.record(tick_result: { results: { phase: { useful: true, elapsed_ms: index } } })
    end
    expect(history.size).to eq(capacity)
    expect(history.recent(limit: 3).map { |entry| entry[:duration_ms] })
      .to eq([capacity + 2, capacity + 3, capacity + 4])
  end

  it 'shares a smaller history limit fairly before applying the page limit' do
    %w[alice bob bob].each do |identity|
      history.record(tick_result: { results: { event: { status: :ok } } }, identity: identity)
    end
    Legion::Settings.with_overlay(gaia: { tick: { history_capacity: 2, history_limit: 1 } }) do
      expect(history.recent(identity: 'alice').size).to eq(1)
      expect(history.recent.size).to eq(1)
      expect(history.recent(limit: 3).size).to eq(2)
      history.record(tick_result: { results: { event: { status: :ok } } }, identity: 'carol')
      expect(history.size).to eq(2)
    end
    expect(history.recent.map { |entry| entry[:identity] }).to eq(%w[bob carol])
  end

  it 'retains a human explanation through unrelated bursts and anonymous or personal idle ticks' do
    action = { results: { review: { status: :completed, meaningful: true, task: 'release' } } }
    idle = { results: { cleanup: { status: :deferred } } }
    Legion::Settings.with_overlay(gaia: { tick: { history_capacity: 4, history_limit: 1 } }) do
      history.record(tick_result: action, identity: 'alice', conversation_id: 'c1', context_key: 'alpha')
      12.times do |i|
        history.record(tick_result: idle, identity: 'bob', conversation_id: "other-#{i}")
        history.record(tick_result: idle)
        history.record(tick_result: idle, identity: 'alice', context_key: 'beta')
      end
      expect(history.size).to eq(4)
      retained = history.recent(identity: 'alice', conversation_id: 'c1').first
      expect(retained).to include(phase: 'review', status: :completed)
      expect(retained).not_to have_key(:context_key)
      expect(history.page(identity: 'alice', conversation_id: 'c1')[:summary])
        .to eq(counts: { completed: 1 }, last_successful_at: retained[:timestamp])
      history.erase_identity!(identity: 'alice', context_key: 'alpha')
      expect(history.recent(identity: 'alice', conversation_id: 'c1')).to be_empty
      expect(history.recent(identity: 'bob')).not_to be_empty
    end
  end

  it 'keeps every event from concurrent writers' do
    writers = 5.times.map do |index|
      Thread.new do
        10.times { history.record(tick_result: { results: { phase: { useful: true } } }, identity: "human-#{index}") }
      end
    end
    writers.each(&:join)
    expect(history.size).to eq(50)
    5.times { |index| expect(history.recent(identity: "human-#{index}").size).to eq(10) }
  end

  context 'with verified personal input' do
    include_context 'a verified GAIA partnership'

    it 'uses the authorized project for event pages and the corresponding latest result' do
      store = Legion::Gaia::Mind::Store.new(database: db, agent_id: agent)
      scope = { identity: person, conversation_id: 'thread' }
      %w[first second].each do |project|
        submit(text: 'Review this change.', id: "event-#{project}", thread: 'thread', project: project)
        page = Legion::Gaia.tick_page(**scope, project: project, limit: 1)
        expect(page[:events]).to contain_exactly(include(exchange_id: "event-#{project}"))
        expect(page[:summary][:counts].values.sum).to be > 1
        key = store.digest(parts: ['project', project])
        expect(Legion::Gaia.tick_result_for(**scope, context_key: key)).to include(exchange_id: "event-#{project}")
      end
      expect(Legion::Gaia.tick_page(**scope)[:events]).to be_empty
      expect(Legion::Gaia.tick_page(**scope, project: 'other')[:events]).to be_empty
      expect(Legion::Gaia.tick_result_for(**scope)).to be_nil
      Legion::Gaia::BondRegistry.record_bond_state!(identity: person, state: :revoked)
      expect(Legion::Gaia.tick_page(**scope, project: 'first')[:events]).to be_empty
      expect(Legion::Gaia.tick_result_for(**scope, context_key: store.digest(parts: %w[project first]))).to be_nil
    end
  end
end
