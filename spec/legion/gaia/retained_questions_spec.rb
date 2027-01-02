# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Retained GAIA questions' do
  include_context 'a migrated GAIA database'

  let(:store) { Legion::Gaia::Mind::Store.new(database: db, agent_id: 'agent-a') }
  let(:mind) { Legion::Gaia::Mind.new(store: store) }
  let(:person) { 'reader-a' }
  let(:first_id) { '6b043c86-ad2a-4124-9776-d7025537ab18' }
  let(:second_id) { '418fc925-8637-45ce-a259-aa96557f5120' }
  let(:wonder) do
    { wonder_id: first_id, question: 'What makes this reset?', score: 0.62,
      domain: :mechanisms, source_trace_ids: ['trace-17'] }
  end

  def source(row)
    { kind: 'wonder', wonder_id: row[:wonder_id], domain: row[:domain].to_s,
      source_trace_ids: row[:source_trace_ids] }
  end

  def accepted_tick(rows:, exchange: 'first', project: nil, runtime: mind, phase_status: :completed, **)
    input = { identity: person, conversation_id: 'conversation', exchange_id: exchange,
              content: 'An unrelated attended message.', project: project }
    expect(runtime.observe(**input)).to include(recorded: true)
    signal = input.slice(:identity, :conversation_id, :exchange_id).merge(
      source_type: :human_direct, value: input[:content]
    )
    results = { working_memory_integration: { status: phase_status, meaningful: true, top_wonders: rows } }
    runtime.complete_tick(**input.slice(:identity, :conversation_id, :exchange_id), signals: [signal], results: results)
  end

  def context(project: nil, runtime: store, **)
    key = project ? runtime.digest(parts: ['project', project]) : 'global'
    runtime.read(identity: person)[:contexts].find { |row| row[:key] == key }
  end

  def captured(row, event: 'first')
    binding = source(row)
    { source: binding, question: row[:question], score: row[:score],
      captured_event: store.digest(parts: ['input', 'conversation', event]),
      revision: store.digest(parts: ['retained_question', binding, row[:question]]) }
  end

  it 'captures every actual WMI row independently of attended wording and preserves it after reopening' do
    second = wonder.merge(wonder_id: second_id, source_trace_ids: [], question: 'What changes the threshold?')
    result = accepted_tick(rows: [wonder, second])
    expect(result).to include(recorded: true)
    expected = [captured(wonder), captured(second)]
    expect(context[:retained_questions]).to eq(expected)
    expect(result[:question_retention_receipt]).to eq(
      candidates: 2,
      outcomes: [
        { retained: true, reason: :captured, opaque_question_id: first_id, source_revision: expected.first[:revision] },
        { retained: true, reason: :captured, opaque_question_id: second_id, source_revision: expected.last[:revision] }
      ]
    )
    observations = store.read(identity: person)[:observations]
    original = Legion::Data::Model::Local::Gaia::Observation.on(database: db).all

    restarted = Legion::Gaia::Mind::Store.new(database: db, agent_id: 'agent-a')
    expect(context(runtime: restarted)[:retained_questions]).to eq(expected)
    expect(restarted.read(identity: person)[:observations]).to eq(observations)
    expect(Legion::Data::Model::Local::Gaia::Observation.on(database: db).all).to eq(original)
    expect(context).not_to have_key(:retained_question)
  end

  it 'keeps equal wording with independent origins and refuses conflicting reuse without changing the first source' do
    second = wonder.merge(wonder_id: second_id)
    accepted_tick(rows: [wonder, second])
    original = context[:retained_questions]
    changed = wonder.merge(source_trace_ids: ['another-trace'], score: 0.99)
    accepted_tick(rows: [changed], exchange: 'second')
    expect(context[:retained_questions]).to eq(original)
    accepted_tick(rows: [wonder.merge(score: 0.99)], exchange: 'third')
    expect(context[:retained_questions]).to eq(original)
  end

  it 'reports capacity per source and leaves the second question available to a later accepted opportunity' do
    second = wonder.merge(wonder_id: second_id)
    Legion::Settings.with_overlay(gaia: { knowledge: { memory_audit_limit: 1 } }) do
      result = accepted_tick(rows: [wonder, second])
      expect(result[:question_retention]).to include(retained: false, reason: :question_capacity,
                                                     source: source(second))
      expect(context[:retained_questions]).to eq([captured(wonder)])
    end
    accepted_tick(rows: [second], exchange: 'second')
    expect(context[:retained_questions]).to eq([captured(wonder), captured(second, event: 'second')])
  end

  it 'does not capture legacy, malformed, failed, idle or unaccepted WMI observations' do
    invalid = [wonder.except(:wonder_id), wonder.except(:domain), wonder.except(:source_trace_ids),
               wonder.merge(question: ''), wonder.merge(score: Float::NAN),
               wonder.merge(source_trace_ids: %w[trace-17 trace-17])]
    accepted_tick(rows: invalid)
    expect(context).not_to have_key(:retained_questions)
    accepted_tick(rows: [wonder], exchange: 'failed', phase_status: :failed)
    expect(context).not_to have_key(:retained_questions)
    idle_results = { working_memory_integration: { top_wonders: [wonder] } }
    expect(mind.complete_tick(identity: person, conversation_id: 'conversation', exchange_id: 'idle',
                              signals: [], results: idle_results)).to be_nil
    expect(context).not_to have_key(:retained_questions)
  end

  it 'reads the legacy singleton and normalizes it only inside the next accepted mutation' do
    accepted_tick(rows: [wonder])
    expected = captured(wonder)
    store.update(identity: person) do |state|
      row = state[:contexts].first
      row[:retained_question] = row.delete(:retained_questions).first
      { recorded: true }
    end
    expect(context[:retained_question]).to eq(expected)
    expect(context).not_to have_key(:retained_questions)
    accepted_tick(rows: [wonder], exchange: 'second')
    expect(context[:retained_questions]).to eq([expected])
    expect(context).not_to have_key(:retained_question)
  end

  it 'keeps rows readable under lower capacity and rejects malformed snapshots atomically' do
    accepted_tick(rows: [wonder, wonder.merge(wonder_id: second_id)])
    expected = context[:retained_questions]
    Legion::Settings.with_overlay(gaia: { knowledge: { memory_audit_limit: 1 } }) do
      expect(context[:retained_questions]).to eq(expected)
    end
    invalid = [expected + [expected.first], [{ **expected.first, revision: 'invalid' }]]
    invalid.each do |rows|
      expect do
        store.update(identity: person, event: ['invalid', rows.to_s]) do |state|
          state[:contexts].first[:retained_questions] = rows
          { recorded: true }
        end
      end.to raise_error(Legion::Gaia::Mind::Store::InvalidUpdate)
      expect(context[:retained_questions]).to eq(expected)
    end
    expect do
      store.update(identity: person) do |state|
        state[:contexts].first[:retained_question] = expected.first
        { recorded: true }
      end
    end.to raise_error(Legion::Gaia::Mind::Store::InvalidUpdate)
  end

  describe 'current source reads' do
    let(:registry) { double('existing scoped registry') }
    let(:installation) { Struct.new(:firmware_loaded).new(true) }
    let(:audit_runner) do
      Class.new do
        def initialize(rows)
          @rows = rows
        end

        def retrieve_by_domain(domain_tag:, limit:, agent_id:, identity:, **)
          rows = @rows.select do |row|
            row[:partition_id] == agent_id && row[:domain_tags].include?(domain_tag) &&
              row.dig(:content_payload, :identity) == identity
          end
          { success: true, traces: rows.first(limit) }
        end

        def retrieve_ranked(trace_ids:, agent_id:, identity:, **)
          rows = @rows.select do |row|
            trace_ids.include?(row[:trace_id]) && row[:partition_id] == agent_id &&
              row.dig(:content_payload, :identity) == identity
          end
          { success: true, traces: rows }
        end
      end.new(%w[pressure temperature].map do |term|
        { trace_id: term, partition_id: store.agent_id, domain_tags: ["owner:#{person}", 'mechanisms'],
          content_payload: { identity: person, context_key: 'global',
                             conversation_id: "prior-#{term}", content: term } }
      end)
    end
    let(:reader) { double('scoped Memory trace reader') }
    let(:trace) do
      { trace_id: 'trace-17', partition_id: store.agent_id, domain_tags: ["partner:#{person}", 'mechanisms'],
        content_payload: { identity: person, context_key: 'global', conversation_id: 'original',
                           generation: store.partner_scope(identity: person),
                           content: 'The latch resets on pressure.' } }
    end

    before do
      accepted_tick(rows: [wonder])
      allow(store).to receive(:current?).and_return(true)
      allow(Legion::Gaia).to receive_messages(agent_id: store.agent_id, private_capability?: true)
      allow(Legion::Gaia::BondRegistry).to receive(:all_bonds).and_return(
        [{ identity: person, observation_generation: store.partner_scope(identity: person) }]
      )
      allow(Legion::Gaia::RunnerHost).to receive(:new).and_call_original
      allow(Legion::Gaia::RunnerHost).to receive(:new).with(
        runner_module: Legion::Extensions::Agentic::Memory::Trace::Runners::Traces, identity: person
      ).and_return(reader)
      allow(reader).to receive(:trace).with(trace_id: 'trace-17', agent_id: store.agent_id, identity: person)
                                      .and_return(found: true, trace: trace)
      allow(registry).to receive(:runner_instances_for).with(identity: person).and_return(Memory_Traces: audit_runner)
    end

    def current_question
      state = store.read(identity: person)
      partner = Legion::Gaia::Mind::Partnership.new(store: store, state: state, context: state[:contexts].first)
      partner.current_question(source: source(wonder))
    end

    it 'uses the actual current source payload in one effective revision without copying it into the snapshot' do
      before = store.read(identity: person)
      current = current_question
      expected = store.digest(parts: [captured(wonder)[:revision], [[trace[:trace_id], trace[:content_payload]]]])
      expect(current).to include(status: :current, source: source(wonder), question: wonder[:question],
                                 revision: expected, trace_ids: ['trace-17'], support: :known)
      trace[:content_payload][:content] = 'The latch resets on temperature.'
      expect(current_question[:revision]).not_to eq(expected)
      expect(store.read(identity: person)).to eq(before)
    end

    it 'projects each independently current question as a bounded Executive subject' do
      second = wonder.merge(wonder_id: second_id, question: 'What changes the threshold?', score: 0.31,
                            source_trace_ids: [])
      accepted_tick(rows: [second], exchange: 'second')
      state = store.read(identity: person)
      partner = Legion::Gaia::Mind::Partnership.new(store: store, state: state, context: state[:contexts].first)

      expect(partner.current_subjects).to eq([
                                               { subject: source(wonder), question: wonder[:question], priority: 0.62 },
                                               { subject: source(second), question: second[:question], priority: 0.31 }
                                             ])
      expect(partner.current_subject_reader(known_only: true).call).to eq([
                                                                            { subject: source(wonder),
                                                                              question: wonder[:question],
                                                                              priority: 0.62 }
                                                                          ])
    end

    it 'holds an adopted question when its exact source reader is unavailable' do
      state = store.read(identity: person)
      context = state[:contexts].first.merge(pursuit: { goals: [{ subject: source(wonder) }] })
      partner = Legion::Gaia::Mind::Partnership.new(store: store, state: state, context: context)
      allow(reader).to receive(:trace).and_return(success: false, found: false, reason: :storage_unavailable)

      expect(partner.current_subjects).to be_nil
    end

    it 'supplies one cached current-subject projection to Executive' do
      state = store.read(identity: person)
      subjects = [{ subject: source(wonder), question: wonder[:question], priority: wonder[:score] }]
      calls = 0
      source_reader = lambda do
        calls += 1
        subjects
      end
      partner = Legion::Gaia::Mind::Partnership.new(
        store: store, state: state, context: state[:contexts].first,
        subjects: source_reader
      )
      captured = nil
      executive = Legion::Extensions::Agentic::Executive::GoalManagement::Initiative
      allow(executive).to receive(:new) do |**options|
        captured = options.fetch(:subjects)
        double('Executive initiative')
      end

      partner.send(:initiative)

      expect(captured.call).to eq(subjects)
      expect(captured.call).to eq(subjects)
      expect(calls).to eq(1)
    end

    it 'withholds wrong scope, removed sources and unavailable reads without exposing material' do
      trace[:content_payload][:context_key] = 'another-project'
      expect(current_question).to eq(status: :withheld, reason: :scope_mismatch)
      allow(reader).to receive(:trace).and_return(found: false)
      expect(current_question).to eq(status: :withheld, reason: :source_withdrawn)
      allow(reader).to receive(:trace).and_return(success: false, found: false, reason: :storage_unavailable)
      expect(current_question).to eq(status: :withheld, reason: :source_unavailable)
    end

    it 'refuses a different relationship generation without reading a trace' do
      allow(Legion::Gaia::BondRegistry).to receive(:all_bonds).and_return(
        [{ identity: person, observation_generation: 'f' * 64 }]
      )
      expect(reader).not_to receive(:trace)
      expect(current_question).to eq(status: :withheld, reason: :scope_mismatch)
    end

    it 'reports exact current questions and unknown consequence without doing work or mutating the source' do
      before = store.read(identity: person)
      result = mind.report(identity: person)
      expect(result[:questions]).to contain_exactly(
        include(source: source(wonder), question: wonder[:question], support: :known,
                considered: false, last_use: nil, consequence: :unknown)
      )
      expect(result[:question]).to eq(result[:questions].first)
      expect(store.read(identity: person)).to eq(before)
    end

    it 'returns a content-free current or withheld source status after reopening' do
      initial = mind.retained_question_status(identity: person, question_id: first_id)
      expect(initial).to include(available: true, question_id: first_id, retained_revision: captured(wonder)[:revision],
                                 status: :current, source_revision: current_question[:revision], support: :known,
                                 trace_count: 1)
      expect(Legion::JSON.dump(initial)).not_to include(wonder[:question], trace[:trace_id])

      reopened_store = Legion::Gaia::Mind::Store.new(database: db, agent_id: store.agent_id)
      allow(reopened_store).to receive(:current?).and_return(true)
      reopened = Legion::Gaia::Mind.new(store: reopened_store)
      expect(reopened.retained_question_status(identity: person, question_id: first_id)).to eq(initial)

      trace[:content_payload][:context_key] = 'another-project'
      withheld = reopened.retained_question_status(identity: person, question_id: first_id)
      expect(withheld).to include(available: true, question_id: first_id, status: :withheld,
                                  reason: :scope_mismatch, trace_count: 1)
      expect(withheld).not_to have_key(:source_revision)
    end

    it 'uses a current wonder as source-linked private Dream evidence without native participants' do
      before = store.read(identity: person)
      effective = current_question[:revision]
      preview = mind.dream_context(identity: person, context_key: 'global')
      expect(preview.dig(:evidence, :questions)).to eq([wonder[:question]])
      expect(preview).not_to have_key(:conversation)
      expect(preview[:retained_question]).to include(id: first_id, revision: effective, source: source(wonder))
      expect(preview[:packed_source_occurrences]).to include(
        field: :questions, text: wonder[:question],
        origins: [include(kind: 'wonder', source: source(wonder), trace_ids: ['trace-17'])]
      )
      expect(store.read(identity: person)).to eq(before)

      Legion::Settings.with_overlay(gaia: { learning: { conversation: { participants: %w[first second] } } }) do
        preview = mind.dream_context(identity: person, context_key: 'global')
        expect(preview.dig(:evidence, :questions)).to eq([wonder[:question]])
        expect(preview.dig(:conversation, :seed)).to eq(wonder[:question])
        expect(preview.dig(:conversation, :seed_origins)).to eq([['wonder', first_id, effective]])
        expect(preview[:packed_source_occurrences]).to include(
          field: :questions, text: wonder[:question],
          origins: [include(kind: 'wonder', source: source(wonder), trace_ids: ['trace-17'])]
        )
        expect(store.read(identity: person)).to eq(before)
      end

      allow(reader).to receive(:trace).and_return(found: false)
      expect(mind.dream_context(identity: person, context_key: 'global')).to be_nil
      allow(reader).to receive(:trace).and_return(found: true, trace: trace)
      trace[:content_payload][:context_key] = 'another-project'
      expect(mind.dream_context(identity: person, context_key: 'global')).to be_nil
    end

    it 'uses a current question only as a local ranking cue over existing facts' do
      state = store.read(identity: person)
      partner = Legion::Gaia::Mind::Partnership.new(store: store, state: state,
                                                    context: state[:contexts].first.merge(knowledge: {}))
      fact = { id: 'a' * 64, kind: 'need', scope: 'standing', topic: 'reset pressure',
               value: 'The pressure latch resets.', source: 'explicit', evidence_ids: [] }
      other = fact.merge(id: 'b' * 64, topic: 'temperature schedule', value: 'The schedule is stable.')
      allow(partner).to receive(:knowledge).and_return(facts: [other, fact], hypotheses: [], episodes: [])
      allow(partner).to receive(:initiative).and_return(double(goals: []))
      thread = partner.thread(conversation_id: 'another')
      expect(partner.prior(conversation: thread, content: 'Hello')).to include(hash_including(id: fact[:id]))

      allow(reader).to receive(:trace).and_return(found: false)
      expect(partner.prior(conversation: thread, content: 'Hello')).to be_empty
    end

    it 'recalls with read and learn only, preserves the use on restart and reconsiders a changed source once' do
      expect(Legion::LLM).not_to receive(:chat)
      expect(Legion::Gaia::Settings.default_learning[:pursue_goals]).to be(true)
      observations = store.read(identity: person)[:observations]
      runtime = Legion::Gaia::Mind.new(store: store, registry: registry, installation: installation)
      allow(store).to receive(:authorized?) { |capability:, **| %i[read learn].include?(capability) }
      Legion::Settings.with_overlay(gaia: { learning: { pursue_goals: false } }) do
        runtime.reconsider_owner(identity: person, context_key: 'global')
        first = context[:retained_questions].first
        expect(first.dig(:last_use, :trace_ids)).to eq(['pressure'])
        marks = Legion::Data::Model::Local::Gaia::Observation.on(database: db).all
        runtime.reconsider_owner(identity: person, context_key: 'global')
        expect(Legion::Data::Model::Local::Gaia::Observation.on(database: db).all).to eq(marks)
        expect(context).not_to have_key(:pursuit)

        reopened = Legion::Gaia::Mind::Store.new(database: db, agent_id: store.agent_id)
        allow(reopened).to receive(:current?).and_return(true)
        expect(context(runtime: reopened)[:retained_questions].first[:last_use]).to eq(first[:last_use])
        trace[:content_payload][:content] = 'The latch resets on temperature.'
        restarted = Legion::Gaia::Mind.new(store: reopened, registry: registry, installation: installation)
        restarted.reconsider_owner(identity: person, context_key: 'global')
        expect(context(runtime: reopened)[:retained_questions].first.dig(:last_use, :trace_ids)).to eq(['temperature'])
        expect(reopened.read(identity: person)[:observations]).to eq(observations)
        expect(Legion::Settings[:gaia][:learning][:pursue_goals]).to be(false)
      end
    end

    it 'adopts one current retained question and binds its plan to the source revision' do
      runtime = Legion::Gaia::Mind.new(store: store, registry: registry, installation: installation)
      observations = store.read(identity: person)[:observations]
      allow(store).to receive(:authorized?) { |capability:, **| %i[read learn pursue].include?(capability) }

      runtime.reconsider_owner(identity: person, context_key: 'global')

      state = store.read(identity: person)
      active = context[:pursuit][:goals].first
      expect(active).to include(subject: source(wonder), evidence_ids: [], status: 'active')
      expect(state[:observations]).to eq(observations)

      reader = Legion::Gaia::Mind::Partnership.new(store: store, state: state, context: context).current_subject_reader
      partner = Legion::Gaia::Mind::Partnership.new(store: store, state: state, context: context, subjects: reader)
      goal_context = partner.send(:goal_context)
      allow(goal_context).to receive(:available?).and_return(false)
      allow(goal_context).to receive(:installation_check).and_return(nil)
      plan = goal_context.plan(goal: active)
      expect(plan).to include(next_action: :prepare_locally, revision: be_a(String))

      trace[:content_payload][:content] = 'The latch resets on temperature.'
      updated_reader = Legion::Gaia::Mind::Partnership.new(store: store, state: state,
                                                           context: context).current_subject_reader
      updated = Legion::Gaia::Mind::Partnership.new(store: store, state: state, context: context,
                                                    subjects: updated_reader)
      updated_context = updated.send(:goal_context)
      allow(updated_context).to receive(:available?).and_return(false)
      allow(updated_context).to receive(:installation_check).and_return(nil)
      expect(updated_context.plan(goal: active)[:revision]).not_to eq(plan[:revision])
    end

    it 'rejects a typed lease when its current retained source changes before use' do
      runtime = Legion::Gaia::Mind.new(store: store, registry: registry, installation: installation)
      allow(store).to receive(:authorized?) { |capability:, **| %i[read learn pursue].include?(capability) }
      runtime.reconsider_owner(identity: person, context_key: 'global')

      now = Time.now.to_i
      operation_id = 'a' * 64
      store.update(identity: person) do |state|
        row = state[:contexts].first
        row[:work_due] = now
        row[:goal_operation] = { id: operation_id, kind: 'initiative', status: 'running', at: now, sequence: 1 }
        { recorded: true }
      end
      state = store.read(identity: person)
      operation = {
        owner: state[:owner], generation: state[:generation], key: 'global', id: operation_id,
        eligible: ->(**) { true }
      }
      claim = runtime.reserve_work(operation: operation, now: now) { true }
      expect(claim.dig(:step, :subject)).to eq(source(wonder))
      expect(runtime.current_work?(claim: claim, now: now)).to be(true)

      trace[:content_payload][:content] = 'The latch resets on temperature.'
      expect(runtime.current_work?(claim: claim, now: now)).to be(false)
    end

    %i[read learn].each do |missing|
      it "does not recall or persist a question use without #{missing}" do
        before = store.read(identity: person)
        runtime = Legion::Gaia::Mind.new(store: store, registry: registry, installation: installation)
        allow(store).to receive(:authorized?) { |capability:, **| capability != missing }
        expect(registry).not_to receive(:runner_instances_for)
        runtime.reconsider_owner(identity: person, context_key: 'global')
        reopened = Legion::Gaia::Mind::Store.new(database: db, agent_id: store.agent_id)
        expect(reopened.read(identity: person)).to eq(before)
      end
    end
  end
end
