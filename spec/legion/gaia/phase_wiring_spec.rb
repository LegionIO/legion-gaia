# frozen_string_literal: true

RSpec.describe Legion::Gaia::PhaseWiring do
  def phase_call(handlers:, phase:, signals: [], prior_results: {}, **context)
    handlers.fetch(phase).call(state: {}, signals: signals, prior_results: prior_results, **context)
  end

  def trace(id:, tags:, content: 'deploy database', strength: 0.5, **)
    { trace_id: id, domain_tags: tags, content_payload: content, strength: strength, associated_traces: [] }
  end

  it 'keeps handler ownership independent of unrelated request metadata' do
    provider = Object.new
    def provider.filter_signals(signals:, **) = { filtered: signals }

    runners = { Attention_Attention: provider }
    scoped = described_class.build_phase_handlers(runner_instances: runners, identity: 'owner')
    tagged = described_class.build_phase_handlers(runner_instances: runners, identity: 'owner', request_id: 'test')
    expect(tagged.keys).to eq(scoped.keys)
    [scoped, tagged].each do |handlers|
      signals = [{ value: 'fixture' }]
      result = phase_call(handlers: handlers, phase: :sensory_processing, signals: signals, identity: 'owner')
      expect(result).to include(status: :completed, filtered: signals)
      refused = phase_call(handlers: handlers, phase: :sensory_processing, signals: signals, identity: 'other')
      expect(refused).to include(status: :unavailable, reason: :identity_mismatch)
    end
  end

  it 'accepts named results without changing explicit evidence or reflection' do
    results = { prediction_engine: { confidence: 0.75 } }
    options = { identity: 'owner', conversation_id: 'thread', signals: [{ value: 'fixture' }] }
    state = described_class.build_cognitive_state(prior_results: results, **options)
    expect(state).to eq(described_class.build_cognitive_state(prior_results: results, **options, request_id: 'test'))
    expect(state.dig(:prediction, :confidence)).to eq(0.75)
    expect(state.dig(:curiosity, :top_question)).to eq('fixture')
    revised = described_class.build_cognitive_state(prior_results: results, previous_reflection: { health: 0.5 })
    expect(revised).to include(prediction: { confidence: 0.75 }, reflection: { health: 0.5 })
  end

  it 'resolves the same registered provider for named calls' do
    stub_const('Legion::ExamplePhase::Runners::Fixture', Module.new)
    expect { described_class.resolve_runner_class(runner_sym: :Fixture) }.to raise_error(ArgumentError, /ext_sym/)
    expect(described_class.resolve_runner_class(ext_sym: :ExamplePhase, runner_sym: :Fixture))
      .to be(Legion::ExamplePhase::Runners::Fixture)
    expect { described_class.resolve_runner_class(ext_sym: :ExamplePhase) }.to raise_error(ArgumentError)
    expect { described_class.build_phase_handlers }.to raise_error(ArgumentError)
    expect { described_class.build_cognitive_state }.to raise_error(ArgumentError)
  end

  it 'preserves phase results from the registry and tick history' do
    mapping = { ext: :Attention, runner: :Attention, fn: :filter_signals }
    expect(described_class.mappings_for(value: mapping)).to eq([mapping])
    results = [{ success: false, error: :storage_failed }, { success: true, count: 1 }]
    combined = described_class.normalize_phase_result(value: results)
    expect(combined).to include(handlers: results, status: :failed, success: false)
    expect(described_class.normalize_prior_results(results: { fixture: results })).to eq(fixture: combined)
    expect(described_class.phase_status(result: combined)).to eq(:failed)
    expect(described_class.meaningful_result?(result: combined)).to be(false)
    expect(described_class.phase_status(result: { success: false })).to eq(:failed)
    expect(described_class.phase_status(result: nil, success: false)).to eq(:skipped)
    expect(described_class.phase_status(result: { deferred: true }, success: false)).to eq(:deferred)
    expect(described_class.normalize_phase_result(value: nil, success: true)).to be_nil
    expect { described_class.phase_status }.to raise_error(ArgumentError)
  end

  def memory_provider(traces:, **)
    Class.new do
      attr_reader :ranked_ids, :calls

      def initialize(traces:, **)
        @traces = traces
        @calls = []
      end

      def retrieve_by_domain(domain_tag:, limit:, agent_id: nil, identity: nil, **)
        @calls << [:query, agent_id, identity, domain_tag]
        { traces: @traces.select { |item| item[:domain_tags].include?(domain_tag) }.first(limit) }
      end

      def retrieve_ranked(trace_ids:, agent_id: nil, identity: nil, **)
        @calls << [:rank, agent_id, identity, trace_ids]
        @ranked_ids = trace_ids
        { success: true, traces: @traces.select { |item| trace_ids.include?(item[:trace_id]) }
                                        .map { |item| { trace: item, score: item[:strength] } } }
      end

      def trace(trace_id:, agent_id: nil, identity: nil, **)
        @calls << [:get, agent_id, identity, trace_id]
        { trace: @traces.find { |item| item[:trace_id] == trace_id } }
      end

      def hebbian_link(trace_id_a:, trace_id_b:, agent_id: nil, identity: nil, **)
        @calls << [:link, agent_id, identity, [trace_id_a, trace_id_b]]
        @coactivations = (@coactivations || 0) + 1
        if @coactivations >= 2
          @traces.find { |item| item[:trace_id] == trace_id_a }[:associated_traces] << trace_id_b
          @traces.find { |item| item[:trace_id] == trace_id_b }[:associated_traces] << trace_id_a
        end
        { linked: true }
      end
    end.new(traces: traces)
  end

  it 'bounds cached signals by the active conversation limit and discards them when retention is disabled' do
    state = { signals: {} }
    attention = Object.new
    def attention.filter_signals(signals:, **)
      { filtered: signals }
    end
    handlers = described_class.build_phase_handlers(
      runner_instances: { Attention_Attention: attention, Memory_Traces: memory_provider(traces: []) },
      phase_state: state
    )
    Legion::Settings.with_overlay(gaia: { tick: { signal_history_capacity: 2 } }) do
      %w[a b a c].each do |conversation|
        phase_call(handlers: handlers, phase: :sensory_processing, signals: [{ value: conversation }],
                   conversation_id: conversation)
      end
      expect(state[:signals].keys).to eq(%w[a c])
    end
    Legion::Settings.with_overlay(gaia: { tick: { signal_history_capacity: 0 } }) do
      phase_call(handlers: handlers, phase: :memory_audit, conversation_id: 'a')
      expect(state[:signals]).to be_empty
    end
  end

  it 'limits public promotion excerpts and can omit both the agenda and reflection' do
    results = { agenda_formation: { agenda: [{ question: 'one' }, { question: 'two' }] },
                dream_reflection: { status: :completed, insight: 'an insight' } }
    policy = { promotion_agenda_limit: 1, promotion_reflection_length: 2 }
    Legion::Settings.with_overlay(gaia: { knowledge: policy }) do
      content = described_class.build_promotion_content(prior_results: results)
      expect(content).to include('Insight: an', 'Agenda: one')
      expect(content).not_to include('two', 'an insight')
    end
    limits = { promotion_agenda_limit: 0, promotion_reflection_length: 0 }
    Legion::Settings.with_overlay(gaia: { knowledge: limits }) do
      expect(described_class.build_promotion_content(prior_results: results)).to be_nil
    end
  end

  describe 'authorized relevant memory' do
    before do
      allow(Legion::Gaia).to receive(:agent_id).and_return('instance-a')
      allow(Legion::Gaia::BondRegistry).to receive(:blocked?).and_return(false)
    end

    it 'ranks only relevant candidates belonging to the current human, without reinforcement' do
      memory = memory_provider(traces: [
                                 trace(id: 'alice', tags: %w[deploy owner:alice]),
                                 trace(id: 'bob', tags: %w[deploy owner:bob], strength: 1.0),
                                 trace(id: 'other', tags: %w[music owner:alice], content: 'violin', strength: 1.0)
                               ])
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: memory }, identity: 'alice'
      )
      result = phase_call(handlers: handlers, phase: :memory_retrieval, identity: 'alice',
                          signals: [{ value: 'deploy database', tags: ['deploy'] }])

      expect(memory.ranked_ids).to eq(['alice'])
      expect(result[:traces].map { |entry| entry[:trace][:trace_id] }).to eq(['alice'])
      expect(result).to include(status: :completed, meaningful: true)
    end

    it 'keeps public and owned candidates separate during retrieval and ranking, then combines their scores' do
      entries = [trace(id: 'private', tags: %w[deploy owner:alice]).merge(partition_id: 'instance-a'),
                 trace(id: 'other', tags: %w[deploy owner:alice]).merge(partition_id: 'instance-b'),
                 trace(id: 'mixed', tags: %w[deploy owner:alice partner:bob]),
                 trace(id: 'foreign', tags: %w[deploy Owner:bob]),
                 trace(id: 'public', tags: ['deploy'], strength: 0.9)]
      memory = memory_provider(traces: entries)
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: memory }, identity: 'alice'
      )

      result = phase_call(handlers: handlers, phase: :memory_retrieval,
                          identity: 'alice', signals: [{ domain: :deploy }])

      expect(result[:traces].map { |entry| entry[:trace][:trace_id] }).to eq(%w[public private])
      expect(memory.calls).to include([:query, 'instance-a', 'alice', 'partner:alice'],
                                      [:query, 'instance-a', 'alice', 'owner:alice'],
                                      [:rank, 'instance-a', 'alice', ['private']],
                                      [:rank, 'instance-a', nil, ['public']])
      expect(memory.calls.select { |method, _, owner, _| method == :query && owner.nil? })
        .to eq([[:query, 'instance-a', nil, 'deploy']])
      expect(memory.calls.map { |call| call[1] }.uniq).to eq(['instance-a'])
    end

    it 'uses only the current conversation for private interactions and rejects missing or inconsistent owners' do
      tags = %w[deploy partner:alice partner_interaction]
      same = { identity: 'alice', conversation_id: 'chat' }
      memory = memory_provider(traces: [
                                 trace(id: 'other', tags: tags, content: same.merge(conversation_id: 'other')),
                                 trace(id: 'unknown', tags: tags, content: same.except(:conversation_id)),
                                 trace(id: 'foreign', tags: tags, content: same.merge(identity: 'bob')),
                                 trace(id: 'prior', tags: tags, content: same)
                               ])
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: memory }, identity: 'alice'
      )
      result = phase_call(handlers: handlers, phase: :memory_retrieval,
                          conversation_id: 'chat', signals: [{ domain: :deploy }])
      expect(memory.ranked_ids).to eq(['prior'])
      expect(result[:traces].map { |item| item[:trace][:trace_id] }).to eq(['prior'])
    end

    it 'rejects a changed conversation during ranking before returning data to advisory consumers' do
      candidate = trace(id: 'a', tags: %w[deploy partner:alice], content: { conversation_id: 'chat' })
      memory = memory_provider(traces: [candidate])
      def memory.retrieve_ranked(trace_ids:, agent_id:, identity:, **)
        @calls << [:rank, agent_id, identity, trace_ids]
        @traces.first[:content_payload] = { conversation_id: 'another', content: 'private history' }
        { success: true, traces: [{ trace: @traces.first, score: 1.0 }], cross_conversation: 'private history' }
      end
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: memory }, identity: 'alice'
      )
      result = phase_call(handlers: handlers, phase: :memory_retrieval,
                          conversation_id: 'chat', signals: [{ domain: :deploy }])
      expect(memory.calls).to include([:rank, 'instance-a', 'alice', ['a']])
      expect(result).to include(status: :skipped, traces: [])
      expect(result).not_to have_key(:cross_conversation)
    end

    it 'keeps an identical conversation ID distinct across private projects' do
      tags = %w[deploy partner:alice]
      current = { identity: 'alice', conversation_id: 'chat', context_key: 'a' * 64 }
      memory = memory_provider(traces: [
                                 trace(id: 'other', tags: tags, content: current.merge(context_key: 'b' * 64)),
                                 trace(id: 'global', tags: tags, content: current.except(:context_key)),
                                 trace(id: 'prior', tags: tags, content: current)
                               ])
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: memory }, identity: 'alice'
      )
      phase_call(handlers: handlers, phase: :memory_retrieval, conversation_id: 'chat',
                 signals: [{ domain: :deploy, context_key: 'a' * 64 }])
      expect(memory.ranked_ids).to eq(['prior'])
    end

    it 'does not downgrade a revoked private lookup to the unscoped backend' do
      allow(Legion::Gaia::BondRegistry).to receive(:blocked?).with(identity: 'alice').and_return(true)
      memory = memory_provider(traces: [])
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: memory }, identity: 'alice'
      )
      result = phase_call(handlers: handlers, phase: :memory_retrieval, signals: [{ domain: :deploy }])
      expect(result).to include(status: :unavailable)
      expect(memory.calls).to be_empty
    end

    it 'keeps prior evidence available when the just-stored interaction would fill the retrieval limit' do
      current = { content: 'review build', exchange_id: 'now' }
      history = { content: 'review build', exchange_id: 'earlier' }
      memory = memory_provider(traces: [
                                 trace(id: 'echo', tags: %w[partner:alice], content: current),
                                 trace(id: 'prior', tags: %w[partner:alice], content: history)
                               ])
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: memory }, identity: 'alice'
      )
      result = Legion::Settings.with_overlay(gaia: { knowledge: { memory_retrieval_limit: 1 } }) do
        phase_call(handlers: handlers, phase: :memory_retrieval, identity: 'alice', exchange_id: 'now',
                   signals: [{ value: 'review build' }])
      end

      expect(result).to include(status: :completed, count: 1)
      expect(memory.ranked_ids).to eq(['prior'])
    end

    it 'does not rank the current frame or its feedback as evidence of a previous interaction' do
      memory = memory_provider(traces: [
                                 trace(id: 'echo', tags: %w[partner:alice deploy], content: { frame_id: 'current' }),
                                 trace(id: 'feedback', tags: %w[owner:alice deploy],
                                       content: { feedback_id: 'current' })
                               ])
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: memory }, identity: 'alice'
      )
      result = phase_call(handlers: handlers, phase: :memory_retrieval, identity: 'alice',
                          signals: [{ frame_id: 'current', domain: :deploy }])
      expect(result).to include(status: :skipped, reason: :no_candidates)
      expect(memory.ranked_ids).to be_nil
    end

    it 'does not pass private identifiers to an old provider with catch-all keywords' do
      runner = Object.new
      def runner.retrieve_by_domain(domain_tag:, **)
        raise "unexpected lookup for #{domain_tag}"
      end

      def runner.retrieve_ranked(trace_ids:, **)
        raise "unexpected ranking for #{trace_ids}"
      end
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: runner }, identity: 'alice'
      )
      result = phase_call(handlers: handlers, phase: :memory_retrieval,
                          identity: 'alice', signals: [{ value: 'deploy' }])
      expect(result).to include(status: :unavailable, reason: :identity_scope_unsupported)
    end

    it 'refuses a private lookup without a stable agent partition' do
      allow(Legion::Gaia).to receive(:agent_id).and_return('default')
      memory = memory_provider(traces: [trace(id: 'private', tags: %w[deploy owner:alice])])
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: memory }, identity: 'alice'
      )
      result = phase_call(handlers: handlers, phase: :memory_retrieval, signals: [{ value: 'deploy' }])
      expect(result).to include(status: :unavailable)
      expect(memory.calls).to be_empty
    end

    it 'does not surface traces attached to a failed scoped lookup' do
      runner = Object.new
      def runner.retrieve_by_domain(domain_tag:, agent_id:, identity:, **)
        { success: false, reason: :local_store_unavailable,
          traces: [{ trace_id: 'stale', domain_tags: [domain_tag], partition_id: agent_id, identity: identity }] }
      end

      def runner.retrieve_ranked(trace_ids:, agent_id:, identity:, **)
        raise "unexpected ranking of #{trace_ids} in #{agent_id}/#{identity}"
      end
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: runner }, identity: 'alice'
      )
      result = phase_call(handlers: handlers, phase: :memory_retrieval, signals: [{ value: 'deploy' }])
      expect(result).to include(status: :failed, reason: :local_store_unavailable, traces: [], meaningful: false)
    end

    it 'does not let an anonymous request see private domain candidates' do
      memory = memory_provider(traces: [trace(id: 'private', tags: %w[deploy owner:alice])])
      handlers = described_class.build_phase_handlers(runner_instances: { Memory_Traces: memory })
      result = phase_call(handlers: handlers, phase: :memory_audit, signals: [{ value: 'deploy', tags: ['deploy'] }])

      expect(result).to include(status: :skipped, reason: :no_candidates, traces: [])
      expect(memory.ranked_ids).to be_nil
    end

    it 'refuses an old global-only memory API rather than borrowing its strongest traces' do
      runner = Object.new
      def runner.retrieve_ranked(**)
        raise 'must not rank without a candidate contract'
      end
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: runner }, identity: 'alice'
      )
      result = phase_call(handlers: handlers, phase: :memory_retrieval,
                          identity: 'alice', signals: [{ value: 'deploy' }])
      expect(result).to include(status: :unavailable, reason: :authorized_candidate_api_unavailable)
    end

    it 'unwraps ranked audit entries, but reports a link only after the store actually links them' do
      memory = memory_provider(traces: [trace(id: 'a', tags: %w[deploy owner:alice]),
                                        trace(id: 'b', tags: %w[deploy owner:alice])])
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: memory, Memory_Consolidation: memory }, identity: 'alice'
      )
      audit = phase_call(handlers: handlers, phase: :memory_audit,
                         identity: 'alice', signals: [{ value: 'deploy', tags: ['deploy'] }])
      first = phase_call(handlers: handlers, phase: :association_walk,
                         identity: 'alice', prior_results: { memory_audit: audit })
      second = phase_call(handlers: handlers, phase: :association_walk,
                          identity: 'alice', prior_results: { memory_audit: audit })

      expect(first).to include(coactivated: true, linked: false, trace_id_a: 'a', trace_id_b: 'b')
      expect(second).to include(linked: true, status: :completed)
      activity = memory.calls.select { |method, *| %i[get link].include?(method) }
      expect(activity.map { |_, agent, owner, _| [agent, owner] }.uniq).to eq([%w[instance-a alice]])
    end

    it 'keeps associations between public traces local to the agent during an authenticated audit' do
      memory = memory_provider(traces: [trace(id: 'a', tags: %w[deploy]), trace(id: 'b', tags: %w[deploy])])
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: memory, Memory_Consolidation: memory }, identity: 'alice'
      )
      audit = phase_call(handlers: handlers, phase: :memory_audit, identity: 'alice', signals: [{ domain: :deploy }])
      first = phase_call(handlers: handlers, phase: :association_walk,
                         identity: 'alice', prior_results: { memory_audit: audit })

      expect(first).to include(coactivated: true, linked: false)
      expect(memory.calls).to include([:link, 'instance-a', nil, %w[a b]])
      expect(memory.calls.map { |call| call[1] }.uniq).to eq(['instance-a'])
    end

    it 'never sends private trace IDs to a legacy association handler' do
      memory = memory_provider(traces: [trace(id: 'a', tags: %w[deploy partner:alice]),
                                        trace(id: 'b', tags: %w[deploy partner:alice])])
      legacy = Object.new
      def legacy.hebbian_link(**)
        raise 'unscoped write'
      end
      handlers = described_class.build_phase_handlers(
        runner_instances: { Memory_Traces: memory, Memory_Consolidation: legacy }, identity: 'alice'
      )
      audit = phase_call(handlers: handlers, phase: :memory_audit, identity: 'alice', signals: [{ domain: :deploy }])
      result = phase_call(handlers: handlers, phase: :association_walk,
                          identity: 'alice', prior_results: { memory_audit: audit })
      expect(result).to include(status: :unavailable, reason: :identity_scope_unsupported)
    end

    it 'does not associate unrelated strong traces or cross public/private boundaries' do
      entries = [trace(id: 'private', tags: %w[deploy owner:alice]), trace(id: 'public', tags: ['deploy']),
                 trace(id: 'other', tags: %w[music owner:alice])].map { |item| { trace: item, score: 1.0 } }
      args = described_class.association_args(
        context: { identity: 'alice', prior_results: { memory_audit: { traces: entries } } }
      )
      expect(args).to include(skip: true, reason: :no_related_candidates)
      expect(described_class.association_args(context: { identity: 'alice',
                                                         prior_results: { memory_audit: { traces: entries } } }))
        .to eq(args)
    end

    it 'permits ordinary public knowledge lookup even when an unrelated memory is strong' do
      args = Legion::Gaia::PhaseWiring::PHASE_ARGS[:knowledge_retrieval].call(
        signals: [{ value: 'deploy diagnosis', source_type: :ambient }],
        prior_results: { memory_retrieval: { traces: [trace(id: 'music', tags: ['music'], strength: 1.0)] } }
      )
      expect(args).to include(text: 'deploy diagnosis', requesting_principal_id: nil)
      expect(args).not_to have_key(:skip)
    end
  end

  describe 'private tick boundaries' do
    it 'does not invoke Apollo, mesh, generative dream handlers or promotion with an authenticated turn' do
      remote = double('outgoing providers')
      %i[retrieve handle_ingest mesh_status reflect_on_dream narrate].each do |method|
        expect(remote).not_to receive(method)
      end
      providers = { Apollo_Request: remote, Apollo_Knowledge: remote, Mesh_Mesh: remote,
                    Reflection_Reflection: remote, Narrator_Narrator: remote }
      handlers = described_class.build_phase_handlers(runner_instances: providers, identity: 'alice')
      prior = { agenda_formation: { agenda: [{ question: 'private question' }] } }
      %i[knowledge_retrieval knowledge_promotion mesh_interface dream_reflection dream_narration].each do |phase|
        result = phase_call(handlers: handlers, phase: phase,
                            signals: [{ value: 'private request' }], prior_results: prior)
        expect(%i[skipped unavailable]).to include(result[:status])
        expect(result[:meaningful]).to be(false)
      end
    end

    it 'checks original signals, retained signals and private historical markers before making a query' do
      public_signal = { source_type: :ambient, value: 'public' }
      inputs = [{ principal_id: 7 }, { identity: 'alice' }, { metadata: { gaia_private: true } },
                { tags: ['partner:alice'] }, { access_scope: :private }, { source_type: :human_direct }]
      inputs.each do |private_signal|
        context = { signals: [public_signal, private_signal],
                    prior_results: { sensory_processing: { filtered: [public_signal] } } }
        expect(Legion::Gaia::PhaseWiring::PHASE_ARGS[:knowledge_retrieval].call(**context))
          .to include(skip: true, reason: :private_knowledge_query)
      end

      prior = { memory_audit: { traces: [{ trace: trace(id: 'personal', tags: ['owner:alice']) }] },
                agenda_formation: { agenda: [{ question: 'sensitive' }] } }
      expect(Legion::Gaia::PhaseWiring::PHASE_ARGS[:knowledge_promotion].call(prior_results: prior))
        .to include(skip: true, reason: :private_promotion_unsupported)
      agenda = { agenda_formation: { agenda: [{ domain: :partner, question: 'private' }] } }
      expect(Legion::Gaia::PhaseWiring::PHASE_ARGS[:dream_narration].call(prior_results: agenda))
        .to include(skip: true, reason: :private_generation)
    end

    it 'sends only mechanical measures to reflection and disables generative enhancement' do
      reflection = Object.new
      def reflection.reflect(tick_results:, enhance: true, **)
        { measured: tick_results, enhanced: enhance }
      end
      handlers = described_class.build_phase_handlers(
        runner_instances: { Reflection_Reflection: reflection }, identity: 'alice'
      )
      prior = { sensory_processing: { filtered: [{ value: 'private' }] },
                prediction_engine: { confidence: 0.6, description: 'sensitive' } }
      result = phase_call(handlers: handlers, phase: :post_tick_reflection, prior_results: prior)
      expect(result).to include(status: :completed, enhanced: false,
                                measured: { prediction_engine: { confidence: 0.6 } })
    end

    it 'refuses a reflection provider without an explicit local mode' do
      legacy = Object.new
      def legacy.reflect(**)
        raise 'unexpected generative call'
      end
      handlers = described_class.build_phase_handlers(
        runner_instances: { Reflection_Reflection: legacy }, identity: 'alice'
      )
      result = phase_call(handlers: handlers, phase: :post_tick_reflection,
                          prior_results: { prediction_engine: { confidence: 0.6 } })
      expect(result).to include(status: :unavailable, reason: :local_reflection_unsupported)
    end

    it 'preserves anonymous public retrieval and promotion' do
      provider = Object.new
      def provider.retrieve(text:, **)
        { query: text }
      end

      def provider.handle_ingest(content:, **)
        { published: content }
      end
      handlers = described_class.build_phase_handlers(
        runner_instances: { Apollo_Request: provider, Apollo_Knowledge: provider }
      )
      prior = { agenda_formation: { agenda: [{ question: 'public question' }] } }
      result = phase_call(handlers: handlers, phase: :knowledge_retrieval, signals: [{ value: 'public request' }])
      expect(result).to include(status: :completed, query: 'public request')
      published = phase_call(handlers: handlers, phase: :knowledge_promotion, prior_results: prior)
      expect(published[:published]).to include('public question')
    end
  end

  describe 'identity evidence' do
    let(:handlers) { described_class.build_phase_handlers(runner_instances: {}, identity: 'alice') }

    it 'consults the live mind with scoped evidence even without a separate identity runner' do
      signals = [{ source_type: :human_direct, exchange_id: 'turn' }]
      prior = { sensory_processing: { filtered: signals } }
      allow(Legion::Gaia).to receive(:mind).and_return(Object.new)
      expect(Legion::Gaia).to receive(:identity_check).with(identity: 'alice', signals: signals,
                                                            prior_results: prior)
                                                      .and_return(entropy: 0.35, observation_count: 3)

      result = phase_call(handlers: handlers, phase: :identity_entropy_check,
                          identity: 'alice', signals: signals, prior_results: prior)
      expect(result).to include(status: :completed, meaningful: true, entropy: 0.35, observation_count: 3)
      expect(result[:elapsed_ms]).to be_a(Numeric)
    end

    it 'skips anonymous and unavailable identities before calling the mind' do
      allow(Legion::Gaia).to receive(:mind).and_return(nil)
      expect(Legion::Gaia).not_to receive(:identity_check)
      anonymous = described_class.build_phase_handlers(runner_instances: {})
      expect(phase_call(handlers: anonymous, phase: :identity_entropy_check))
        .to include(status: :skipped, reason: :authenticated_identity_required)
      expect(phase_call(handlers: handlers, phase: :identity_entropy_check))
        .to include(status: :skipped, reason: :mind_unavailable)
      expect(phase_call(handlers: handlers, phase: :identity_entropy_check, identity: 'bob'))
        .to include(status: :unavailable, reason: :identity_mismatch)
    end

    it 'never reports a neutral default with no observations as demonstrated learning' do
      allow(Legion::Gaia).to receive(:mind).and_return(Object.new)
      allow(Legion::Gaia).to receive(:identity_check).and_return(entropy: 0.5, observation_count: 0)

      result = phase_call(handlers: handlers, phase: :identity_entropy_check)
      expect(result).to include(status: :skipped, reason: :no_observations, meaningful: false)
    end

    it 'never falls back to a global identity runner when the local mind is missing' do
      legacy = double('legacy fingerprint')
      expect(legacy).not_to receive(:check_entropy)
      allow(Legion::Gaia).to receive(:mind).and_return(nil)
      wired = described_class.build_phase_handlers(runner_instances: { Identity_Identity: legacy }, identity: 'alice')
      result = phase_call(handlers: wired, phase: :identity_entropy_check, signals: [{ value: 'private' }])
      expect(result).to include(status: :skipped, reason: :mind_unavailable)
    end
  end

  describe 'truthful phase outcomes' do
    it 'retains a primary failure when a later handler succeeds' do
      result = described_class.normalize_phase_result(value: [{ success: false, error: :storage_failed },
                                                              { success: true, synced: 2 }])
      expect(result).to include(status: :failed, success: false, error: :storage_failed)
      expect(result[:handlers].last).to include(synced: 2)
    end

    it 'does not call partial availability a successful phase' do
      result = described_class.normalize_phase_result(value: [{ cognitive_health: 0.7 },
                                                              { status: :unavailable, reason: :missing_handler }])
      expect(result).to include(status: :partial, success: false)
      expect(result[:handlers].last).to include(reason: :missing_handler)
    end

    it 'retains deferred maintenance instead of counting last maintenance totals as new work' do
      result = { decayed: 100, deferred: true, reason: :background_decay_actor }
      expect(described_class.phase_status(result: result)).to eq(:deferred)
      expect(described_class.meaningful_result?(result: result)).to be(false)
    end

    it 'does not count empty success, missing candidates, or a failed provider as useful work' do
      expect(described_class.phase_status(result: { success: true })).to eq(:skipped)
      expect(described_class.phase_status(result: { success: true, traces: [] })).to eq(:skipped)
      expect(described_class.phase_status(result: { success: false })).to eq(:failed)
    end

    it 'preserves the other provider outcome even when the first handler raises' do
      failed = Object.new
      def failed.reflect_on_bonds(identity:, **)
        raise "storage unavailable for #{identity}"
      end
      other = Object.new
      def other.sync_partner_knowledge(identity:, **)
        raise "background work must not execute for #{identity}"
      end
      # Exercise composite failure handling without scheduling a second
      # private knowledge extraction as part of partner reflection.
      handler = described_class.build_phase_handler(
        phase: :composite,
        value: [{ ext: :Social, runner: :Attachment, fn: :reflect_on_bonds },
                { ext: :Social, runner: :Calibration, fn: :sync_partner_knowledge }],
        runner_instances: { Social_Attachment: failed, Social_Calibration: other }, identity: 'alice'
      )
      result = handler.call(state: {}, signals: [], prior_results: {}, identity: 'alice')
      expect(result).to include(status: :failed)
      expect(result[:handlers].map { |item| item[:status] }).to eq(%i[failed deferred])
      expect(result.to_s).not_to include('alice', 'storage unavailable')
    end

    it 'reports the original phase failure and keeps its message out of the result' do
      expect(described_class).to receive(:handle_exception) do |error, level:, operation:, phase:, **|
        expect(error).to be_a(IOError)
        expect(error.backtrace).not_to be_empty
        expect(error.message).to eq('private signal')
        expect([level, operation, phase]).to eq([:warn, 'gaia.phase_wiring.phase_handler', :sensory_processing])
      end
      result = described_class.timed_phase_result(phase: :sensory_processing) { raise IOError, 'private signal' }
      expect(result).to include(status: :failed, error: 'IOError', meaningful: false)
      expect(result).not_to have_key(:message)
    end

    it 'lets programming errors surface through the phase timer' do
      [ArgumentError, NoMethodError, NotImplementedError, TypeError, FrozenError].each do |error|
        expect do
          described_class.timed_phase_result(phase: :sensory_processing) { raise error, 'provider bug' }
        end.to raise_error(error)
      end
    end
  end

  describe 'decision consumers' do
    before do
      allow(Legion::Gaia).to receive(:agent_id).and_return('instance-a')
      allow(Legion::Gaia::BondRegistry).to receive(:blocked?).and_return(false)
    end

    it 'keeps human observations bound to the incoming exchange even when replying to a previous exchange' do
      current = { identity: 'alice', conversation_id: 'chat', observed_exchange_id: 'now', exchange_id: 'previous' }
      context = { identity: 'alice', conversation_id: 'chat', exchange_id: 'now', signals: [], prior_results: {},
                  partner_observations: [current, current.merge(observed_exchange_id: 'previous'),
                                         current.merge(conversation_id: 'other'), current.merge(identity: 'bob')] }

      %i[social_cognition theory_of_mind].each do |phase|
        expect(Legion::Gaia::PhaseWiring::PHASE_ARGS[phase].call(**context)[:human_observations]).to eq([current])
      end
      emotion = Legion::Gaia::PhaseWiring::PHASE_ARGS[:emotional_evaluation]
      expect(emotion.call(**context)).to eq(skip: true, reason: :no_attended_signal)
      signal = { source_type: :human_direct, domain: 'release_review', value: 'Can we ship?' }
      expect(emotion.call(**context, signals: [signal])).to eq(signal: signal, source_type: :human_direct)
    end

    it 'uses attended public input instead of the last raw signal for knowledge and prediction' do
      selected = { value: 'urgent deploy', source_type: :ambient }
      context = { signals: [selected, { value: 'unrelated background' }],
                  prior_results: { sensory_processing: { filtered: [selected] } },
                  exchange_id: 'e1' }
      knowledge = Legion::Gaia::PhaseWiring::PHASE_ARGS[:knowledge_retrieval].call(**context)
      prediction = Legion::Gaia::PhaseWiring::PHASE_ARGS[:prediction_engine].call(**context)
      expect(knowledge[:text]).to eq('urgent deploy')
      expect(prediction.dig(:context, :signal)).to eq(selected)
    end

    it 'does not fall back to dropped signals when attention rejects them all' do
      args = Legion::Gaia::PhaseWiring::PHASE_ARGS[:knowledge_retrieval].call(
        signals: [{ value: 'background noise' }], prior_results: { sensory_processing: { filtered: [] } }
      )
      expect(args).to include(skip: true, reason: :no_attended_signal)
    end

    it 'turns a relevant correction into corrective decision input without marking a task complete' do
      memory = { traces: [{ trace: trace(id: 'c', tags: %w[deploy correction owner:alice]), score: 0.9 }] }
      state = described_class.build_cognitive_state(prior_results: { memory_retrieval: memory }, identity: 'alice')
      expect(state[:reflection]).to include(pending_adaptations: 1, recent_severity: :correction)
      expect(state[:reflection][:health]).to be < 1.0
    end

    it 'keeps an intention proposal distinct from verified task completion' do
      volition = Object.new
      def volition.form_intentions(**)
        { new_intentions: [{ intention_id: 'i1', goal: 'deploy carefully' }], active_intentions: 1 }
      end
      handlers = described_class.build_phase_handlers(
        runner_instances: { Volition_Volition: volition }, identity: 'alice'
      )
      result = phase_call(handlers: handlers, phase: :action_selection, identity: 'alice')
      expect(result).to include(status: :completed, outcome: :intention_proposed, task_completed: false)
    end

    it 'uses measured prediction accuracy only after real outcomes exist' do
      prediction = Class.new do
        attr_accessor :outcomes

        def prediction_accuracy(identity:, agent_id:, domain:, **)
          { accuracy: 0.25, total_outcomes: (@outcomes || {}).fetch([agent_id, identity, domain], 0) }
        end

        def predict(identity:, agent_id:, confidence: 0.8, **)
          { prediction_id: "#{agent_id}:#{identity}:p1", confidence: confidence, actionable: confidence >= 0.5 }
        end
      end.new
      handlers = described_class.build_phase_handlers(
        runner_instances: { Prediction_Prediction: prediction }, identity: 'alice'
      )
      request = { value: 'deploy', domain: 'deploy' }
      initial = phase_call(handlers: handlers, phase: :prediction_engine, signals: [request])
      prediction.outcomes = { %w[instance-a alice deploy] => 4 }
      calibrated = phase_call(handlers: handlers, phase: :prediction_engine, signals: [request])
      elsewhere = phase_call(handlers: handlers, phase: :prediction_engine,
                             signals: [request.merge(context_key: 'a' * 64)])
      expect(initial).to include(confidence: 0.8, actionable: true)
      expect(initial).not_to have_key(:accuracy)
      expect(calibrated).to include(confidence: 1.0 / 3, accuracy: 0.25, total_outcomes: 4, actionable: false)
      expect(elsewhere).to include(confidence: 0.8)
      expect(elsewhere).not_to have_key(:accuracy)
      expect(described_class.homeostasis_inputs(context: { prior_results: { prediction_engine: initial } })).to eq({})
      expect(described_class.homeostasis_inputs(context: { prior_results: { prediction_engine: calibrated } }))
        .to eq(prediction_engine: { accuracy: 0.25, total_outcomes: 4 })
    end

    it 'refuses prediction when a provider treats agent_id as an ignored extra' do
      legacy = Object.new
      def legacy.predict(identity:, **)
        raise "unsafe prediction for #{identity}"
      end
      handlers = described_class.build_phase_handlers(
        runner_instances: { Prediction_Prediction: legacy }, identity: 'alice'
      )
      result = phase_call(handlers: handlers, phase: :prediction_engine, signals: [{ value: 'private' }])
      expect(result).to include(status: :unavailable, reason: :identity_scope_unsupported)
    end

    it 'uses typed correlation and opaque comparison values instead of forwarding private words or recalled data' do
      request = { domain: 'shipping', description: 'private description', expected_outcome: 'private value' }
      args = described_class.prediction_args(
        context: {
          identity: 'alice', conversation_id: 'chat', exchange_id: 'one', prediction_request: request,
          signals: [{ source_type: :human_direct, value: 'private turn', context_key: 'a' * 64 }],
          prior_results: { memory_retrieval: { traces: [{ content_payload: 'private trace' }] } }
        }
      )
      expect(args).to include(identity: 'alice', agent_id: 'instance-a')
      expect(args[:context]).to include(conversation_id: 'chat', exchange_id: 'one', context_key: 'a' * 64)
      expect(args.to_s).not_to include('private')
      expect(args.dig(:context, :prediction_claim, :expected_outcome))
        .to eq(described_class.prediction_value(value: 'private value', exchange_id: 'one'))
    end

    it 'generates a gradable prediction only from an explicit correlated claim and expected comparison' do
      prediction = Class.new do
        attr_reader :claims

        def predict(identity:, agent_id:, description: nil, context: {}, **)
          @claims ||= Hash.new { |claims, owner| claims[owner] = [] }
          @claims[identity] << { description: description, context: context, agent_id: agent_id }
          { prediction_id: "p#{@claims[identity].size}", confidence: 0.8 }
        end
      end.new
      handlers = described_class.build_phase_handlers(
        runner_instances: { Prediction_Prediction: prediction }, identity: 'alice'
      )
      claim = { domain: 'deploy', description: 'The health check will pass', expected_outcome: false }
      invalid = phase_call(handlers: handlers, phase: :prediction_engine, identity: 'alice', exchange_id: 'e1',
                           signals: [{ value: 'deploy' }],
                           prediction_request: claim.except(:expected_outcome))
      uncorrelated = phase_call(handlers: handlers, phase: :prediction_engine,
                                identity: 'alice', signals: [{ value: 'deploy' }],
                                prediction_request: claim)
      stated = phase_call(handlers: handlers, phase: :prediction_engine, identity: 'alice', exchange_id: 'e1',
                          signals: [{ value: 'deploy' }], prediction_request: claim)
      heuristic = phase_call(handlers: handlers, phase: :prediction_engine, identity: 'alice', exchange_id: 'e2',
                             signals: [{ value: 'deploy' }])

      expect(invalid).to include(status: :unavailable, reason: :invalid_prediction_request)
      expect(uncorrelated).to include(status: :unavailable, reason: :prediction_correlation_required)
      expect(stated).to include(prediction_id: 'p1', prediction_kind: :stated_claim, outcome_verifiable: true,
                                prediction_claim: claim.merge(description: 'Stated outcome'))
      expect(prediction.claims['alice'].first).to include(description: 'Stated outcome', agent_id: 'instance-a')
      expect(prediction.claims['alice'].first.dig(:context, :prediction_claim, :expected_outcome)).to be(false)
      expect(heuristic).to include(prediction_kind: :heuristic, outcome_verifiable: false, prediction_claim: nil)
    end

    it 'refuses a claim when an old provider silently swallows its description keyword' do
      prediction = Object.new
      def prediction.predict(identity:, **)
        raise "unsupported claim must not be generated for #{identity}"
      end
      handlers = described_class.build_phase_handlers(
        runner_instances: { Prediction_Prediction: prediction }, identity: 'alice'
      )
      claim = { domain: 'deploy', description: 'The deployment will finish', expected_outcome: 'finished' }
      result = phase_call(handlers: handlers, phase: :prediction_engine, identity: 'alice', exchange_id: 'e1',
                          signals: [{ value: 'deploy' }], prediction_request: claim)
      expect(result).to include(status: :unavailable, reason: :stated_prediction_unsupported)
    end

    it 'submits to and competes on the same live workspace, and feeds its winner to action selection' do
      workspace = Class.new do
        attr_reader :candidates

        def submit_for_broadcast(content:, salience:, **)
          @candidates ||= []
          @candidates << [content, salience]
          { success: true }
        end

        def run_competition(**)
          content, = @candidates.max_by(&:last)
          { success: true, broadcast: { content: content } }
        end
      end.new
      handlers = described_class.build_phase_handlers(
        runner_instances: { GlobalWorkspace_GlobalWorkspace: workspace }, identity: 'alice'
      )
      attended = [{ value: 'low', attention_score: 0.2 }, { value: 'priority', attention_score: 0.95 }]
      result = phase_call(handlers: handlers, phase: :global_workspace,
                          identity: 'alice', conversation_id: 'c1', exchange_id: 'e1',
                          prior_results: { sensory_processing: { filtered: attended } })
      state = described_class.build_cognitive_state(
        prior_results: { global_workspace: result }, identity: 'alice', signals: attended
      )
      expect(workspace.candidates.map(&:first)).to all(match(/\A[\da-f-]{36}\z/))
      expect(state.dig(:curiosity, :top_question)).to eq('priority')
      expect(state.dig(:emotion, :arousal)).to eq(0.95)
    end

    it 'uses the live candidate limit independently for attended signals and recalled traces' do
      traces = %w[one two].map { |id| trace(id: id, tags: %w[deploy]) }
      context = { signals: [{ value: 'a' }, { value: 'b' }], prior_results: { memory_retrieval: { traces: traces } } }
      candidates = -> { described_class.workspace_candidates(context: context, scope: {}) }
      expect(candidates.call.size).to eq(4)
      Legion::Settings.with_overlay(gaia: { tick: { workspace_candidates_per_source: 1 } }) do
        expect(candidates.call.map { |row| row[:source] }.uniq.size).to eq(2)
        expect(candidates.call.size).to eq(2)
      end
    end

    it 'uses configured domain and token limits without admitting owner tags' do
      context = { signals: [{ domain: :deploy, tags: %w[owner:private db], value: 'db on go' }] }
      Legion::Settings.with_overlay(gaia: { knowledge: { memory_domain_limit: 1, min_term_length: 2 } }) do
        query = described_class.memory_query(context: context, audit: false)
        expect(query[:domains]).to eq(%w[deploy])
        expect(described_class.relevant_trace?(trace: trace(id: 'one', tags: [], content: 'db'),
                                               query: query)).to be(true)
      end
      expect(described_class.memory_query(context: context, audit: false)).to include(terms: [], domains: %w[deploy db])
    end

    it 'does not call an empty workspace competition meaningful' do
      workspace = Object.new
      def workspace.submit_for_broadcast(**)
        raise 'no candidates'
      end

      def workspace.run_competition(**)
        raise 'no candidates'
      end
      handlers = described_class.build_phase_handlers(runner_instances: { GlobalWorkspace_GlobalWorkspace: workspace })
      expect(phase_call(handlers: handlers, phase: :global_workspace))
        .to include(status: :skipped, reason: :no_candidates)
    end

    it 'retains only measured reflection fields and recognized severity' do
      reflection = { cognitive_health: 0.2, reflections_generated: 1,
                     new_reflections: [{ severity: :critical, observation: 'private text' }] }
      expect(described_class.extract_reflection_state(reflection: reflection))
        .to eq(health: 0.2, pending_adaptations: 1, recent_severity: :critical)
      reflection[:new_reflections].first[:severity] = 'private text'
      expect(described_class.extract_reflection_state(reflection: reflection))
        .to eq(health: 0.2, pending_adaptations: 1)
      expect(described_class.extract_reflection_state(reflection: reflection.merge(cognitive_health: Float::NAN)))
        .to be_empty
      expect(described_class.extract_reflection_state(reflection: reflection.merge(reflections_generated: -1)))
        .to be_empty
    end

    it 'refuses a human scope on the anonymous shared handler set' do
      provider = Object.new
      def provider.filter_signals(**)
        raise 'anonymous host must not receive human state'
      end
      handlers = described_class.build_phase_handlers(runner_instances: { Attention_Attention: provider })
      result = phase_call(handlers: handlers, phase: :sensory_processing,
                          identity: 'alice', signals: [{ value: 'private' }])
      expect(result).to include(status: :unavailable, reason: :identity_mismatch)
    end
  end
end
