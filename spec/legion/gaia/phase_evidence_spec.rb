# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/agentic/affect/emotion'
require 'legion/extensions/agentic/attention/focus'
require 'legion/extensions/agentic/executive/volition'
require 'legion/extensions/agentic/learning/curiosity/helpers/constants'
require 'legion/extensions/agentic/learning/curiosity/helpers/wonder'
require 'legion/extensions/agentic/learning/curiosity/helpers/wonder_store'
require 'legion/extensions/agentic/learning/curiosity/helpers/gap_detector'
require 'legion/extensions/agentic/learning/curiosity/runners/curiosity'

RSpec.describe Legion::Gaia, 'evidence for active decisions' do
  include_context 'a verified GAIA partnership'

  def familiarity(result)
    result.dig(:results, :emotional_evaluation, :valence, :familiarity)
  end

  def score(result)
    result.dig(:results, :sensory_processing, :filtered, 0, :attention_score)
  end

  def verification(id:, success: true, **)
    described_class.record_method_outcome(
      identity: person, task: task, focus: 'rollback', method: 'contract_diff', project: 'red',
      success: success, evidence_id: id, source: 'verified', verified: true, **
    )
  end

  it 'counts each accepted task once and restores only the matching project and owner' do
    prompt = 'Review the release.'
    first = submit(text: prompt, id: 'one', project: 'red')
    expect(familiarity(first)).to eq(0.0)
    duplicate = described_class.observe_turn(identity: person, conversation_id: 'c', exchange_id: 'one',
                                             content: prompt, project: 'red')
    expect(duplicate).to include(observed: false, reason: :duplicate)
    blue = submit(text: prompt, project: 'blue')
    expect(familiarity(blue)).to eq(0.0)
    expect(score(blue)).to eq(score(first))
    expect(familiarity(submit(text: prompt, user: 'someone-else', project: 'red'))).to eq(0.0)
    restart
    repeated = submit(text: prompt, project: 'red')
    expect(familiarity(repeated)).to eq(0.01)
    expect(score(repeated)).to be < score(first)
    expect(familiarity(submit(text: 'Review the code.', project: 'red'))).to eq(0.0)
  end

  it 'clears only the revoked task count on already queued turns for that owner and project' do
    prompt = 'Review the release.'
    inputs = [[person, 'red', prompt], [person, 'blue', prompt], ['another', 'red', prompt],
              [person, 'red', 'Review this pull request.']]
    fresh = inputs.map { |user, project, text| submit(text: text, user: user, project: project) }
    queued = inputs + [[person, 'red', 'Stop checking rollback for releases.']]
    queued.each_with_index do |(identity, project, content), index|
      accepted = described_class.observe_turn(identity: identity, project: project, content: content,
                                              conversation_id: 'c', exchange_id: "queued-#{index}")
      expect(accepted[:observed]).to be(true)
    end
    ticks = Array.new(queued.length) { described_class.heartbeat }
    expect(ticks.map { |tick| tick[:exchange_id] }).to eq(queued.each_index.map { |index| "queued-#{index}" })
    expect(ticks.map { |tick| familiarity(tick) }).to eq([0.0, 0.01, 0.01, 0.01, 0.0])
    expect(score(ticks.first)).to eq(score(fresh.first))
    expect(score(ticks[1])).to be < score(fresh[1])
  end

  it 'keeps true exposure counts when a temporary Affect setting saturates early' do
    prompt = 'Review the release.'
    turns = Legion::Settings.with_overlay(extensions: { agentic: { affect: { emotion: {
                                            valence: { familiarity_saturation: 1 }
                                          } } } }) do
      Array.new(5) { submit(text: prompt, project: 'red') }
    end
    expect(turns.map { |turn| familiarity(turn) }).to eq([0.0, 1.0, 1.0, 1.0, 1.0])
    expect(turns.map { |turn| score(turn) }.each_cons(2).all? { |left, right| left > right }).to be(true)
    restart
    resumed = submit(text: prompt, project: 'red')
    expect(familiarity(resumed)).to eq(0.05)
    expect(score(resumed)).to be < score(turns.last)
  end

  it 'uses the current accepted goal when attending to an otherwise identical release turn' do
    submit(text: 'For releases, always check rollback first.', project: 'red')
    restart
    current = score(submit(text: 'Can we ship?', project: 'red'))
    restart
    other = score(submit(text: 'Can we ship?', project: 'blue'))
    expect(current).to be > other
    submit(text: 'Stop checking rollback for releases.', project: 'red')
    restart
    withdrawn = submit(text: 'Can we ship?', project: 'red')
    expect(score(withdrawn)).to eq(other)
    expect(familiarity(withdrawn)).to eq(0.0)
  end

  it 'requires distinct current checks and lowers confidence after a contrary outcome' do
    first = submit(text: 'For releases, always check rollback first.', project: 'red')
    expect(first.dig(:results, :gut_instinct)).to include(confidence: 0.0, reliable: false)
    expect(verification(id: 'one')).to include(recorded: true)
    expect(verification(id: 'one')).to include(recorded: false)
    expect(verification(id: 'elsewhere', project: 'blue')).to include(recorded: true)
    expect(verification(id: 'two')).to include(recorded: true)
    restart
    supported = submit(text: 'Can we ship?', project: 'red').dig(:results, :gut_instinct)
    expect(supported).to include(support_count: 2, contradiction_count: 0, reliable: true)
    expect(supported.keys & %i[event_id event_ids memory_signals]).to be_empty
    expect(verification(id: 'opposing', success: false)).to include(recorded: true)
    mixed = submit(text: 'Can we ship?', project: 'red').dig(:results, :gut_instinct)
    expect(mixed).to include(support_count: 2, contradiction_count: 1, reliable: false)
    expect(mixed[:confidence]).to be < supported[:confidence]
    submit(text: 'Stop checking rollback for releases.', project: 'red')
    expect(submit(text: 'Can we ship?', project: 'red').dig(:results, :gut_instinct))
      .to include(support_count: 0, contradiction_count: 0, reliable: false)
  end

  def drive(outcomes)
    handlers = described_class.registry.phase_handlers_for(identity: person)
    scope = { identity: person, conversation_id: 'thread', exchange_id: 'turn', context_key: 'global' }
    observation = scope.merge(generation: 'a' * 64, event_id: 'b' * 64, observed_exchange_id: 'turn')
    signal = scope.merge(source_type: :human_direct, domain: task, value: 'Verify the rollout.')
    evidence = Legion::Gaia::Mind::Attention::Evidence.new(
      **observation.slice(:generation, :event_id, :context_key), domain: task, domain_count: 2,
                                                                 wonders: [], outcomes: outcomes
    )
    sample = { urgency: 0.9, novelty: 0.0, importance: 0.9, familiarity: 0.0 }
    prior = { sensory_processing: { filtered: [signal] }, prediction_engine: { confidence: 0.12 },
              emotional_evaluation: { valence: sample, arousal: Math.hypot(0.9, 0.9) / 2 } }
    options = scope.merge(state: {}, signals: [signal], partner_observations: [observation],
                          prior_results: prior, attention_evidence: evidence)
    prior[:gut_instinct] = handlers.fetch(:gut_instinct).call(**options)
    handlers.fetch(:action_selection).call(**options).fetch(:dominant_drive)
  end

  it 'changes the next Executive decision only for independent supporting outcomes' do
    supporting = %w[a b].map { |id| { event_id: id * 64, direction: :support } }
    expect(drive([])).to eq(:epistemic)
    expect(drive([supporting.first] * 5)).to eq(:epistemic)
    expect(drive(supporting)).to eq(:urgency)
    expect(drive(supporting + [{ event_id: 'c' * 64, direction: :contradict }])).to eq(:epistemic)
  end

  it 'keeps a failed retrieval distinct from an observed gap and isolates temporary questions' do
    handlers = described_class.registry.phase_handlers_for(identity: person)
    ask = lambda do |memory, project|
      handlers.fetch(:working_memory_integration).call(
        state: {}, identity: person, conversation_id: 'c', exchange_id: 'turn',
        signals: [{ source_type: :human_direct, identity: person, context_key: project }],
        prior_results: { memory_retrieval: memory }
      )
    end
    empty = { status: :skipped, reason: :no_candidates, traces: [] }
    unavailable = { status: :unavailable, reason: :storage_unavailable, traces: [] }
    expect(ask.call(unavailable, 'global')).to include(gaps_detected: 0, active_count: 0)
    expect(ask.call(empty.merge(status: :failed), 'global')).to include(gaps_detected: 0, active_count: 0)
    expect(ask.call(empty, 'global')).to include(gaps_detected: 1, wonders_created: 1)
    expect(ask.call(unavailable, 'f' * 64)).to include(gaps_detected: 0, active_count: 0)
  end

  it 'continues a native wonder in its project until withdrawal or restart without sharing it' do
    path = File.expand_path('../../../examples/conversations/rehearsal.json', __dir__)
    turn = Legion::JSON.load(File.read(path)).fetch(:turns).fetch(:pattern)
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      input = Legion::JSON.load(messages.first.fetch(:content))
      value = if input[:candidates]
                { checks: input[:candidates].map { |item| { ref: item[:ref], supported: true } } }
              else
                turn.fetch(:interpretation).merge(direction: { check: '', countercheck: '', evidence: '', ref: '' })
              end
      narration(text: Legion::JSON.dump(value))
    end
    contact = described_class.observe_turn(identity: person, project: 'red', content: turn.fetch(:human),
                                           conversation_id: 'thread', exchange_id: 'one')
    red = contact.fetch(:context_key)
    store = Legion::Gaia::Mind::Store.new(database: db, agent_id: agent)
    blue = store.digest(parts: %w[project blue])
    handlers = described_class.registry.phase_handlers_for(identity: person)
    detect = lambda do |project|
      signal = { identity: person, source_type: :human_direct, context_key: project }
      handlers.fetch(:working_memory_integration).call(
        state: {}, identity: person, context_key: project, signals: [signal],
        prior_results: { memory_retrieval: { status: :skipped, reason: :no_candidates, traces: [] } }
      )
    end
    agenda = lambda do |project, owner = person|
      described_class.registry.phase_handlers_for(identity: owner).fetch(:agenda_formation).call(
        state: {}, identity: owner, context_key: project, signals: [], prior_results: {}
      ).fetch(:agenda)
    end

    first = detect.call(red).fetch(:top_wonders).first.fetch(:wonder_id)
    expect(detect.call(red)).to include(wonders_created: 0)
    expect(agenda.call(red).map { |item| item.dig(:metadata, :wonder_id) }).to include(first)
    Legion::Settings.with_overlay(gaia: { tick: { signal_history_capacity: 0 } }) do
      expect(agenda.call(red).map { |item| item.dig(:metadata, :wonder_id) }).to include(first)
    end
    described_class.observe_turn(identity: person, project: 'blue', content: turn.fetch(:human),
                                 conversation_id: 'thread', exchange_id: 'blue')
    second = detect.call(blue).fetch(:top_wonders).first.fetch(:wonder_id)
    expect(second).not_to eq(first)
    expect(agenda.call(red, 'other')).to be_empty
    expect(described_class.registry.runner_instances.fetch(:Curiosity_Curiosity).form_agenda[:agenda]).to be_empty
    described_class.registry.rediscover
    expect(agenda.call(red).map { |item| item.dig(:metadata, :wonder_id) }).to include(first)
    concept = report(project: 'red').fetch(:hypotheses).first
    expect(described_class.record_concept_feedback(identity: person, project: 'red', concept_id: concept.fetch(:id),
                                                   outcome: 'forgotten', confirm: true, evidence_id: 'withdraw'))
      .to include(recorded: true)
    expect(agenda.call(red)).to be_empty
    expect(agenda.call(blue).map { |item| item.dig(:metadata, :wonder_id) }).to include(second)
    restart
    expect(agenda.call(blue)).to be_empty
  end

  describe 'promoting a public curiosity agenda' do
    let(:wiring) { Legion::Gaia::PhaseWiring }
    let(:question) { '¿Qué prueba confirma el orden de despliegue?' }
    let(:runner) { described_class.registry.runner_instances_for(identity: nil).fetch(:Curiosity_Curiosity) }
    let(:agenda) do
      runner.generate_wonder(question: question, domain: :releases)
      handlers = described_class.registry.phase_handlers_for(identity: nil)
      handlers.fetch(:agenda_formation).call(state: {}, signals: [], prior_results: {})
    end

    def promotion(result:, **context)
      wiring::PHASE_ARGS.fetch(:knowledge_promotion).call(prior_results: { agenda_formation: result }, **context)
    end

    it 'passes only the actual summary to the Apollo mapping before and after serialization' do
      expect(agenda).to include(status: :completed, meaningful: true, source: :curiosity)
      [agenda, Legion::JSON.load(Legion::JSON.dump(agenda))].each do |result|
        expect(promotion(result: result)).to eq(content: "Dream cycle synthesis: Agenda: #{question}",
                                                content_type: :observation, tags: %w[dream_cycle promoted],
                                                source_agent: 'gaia', source_channel: 'dream_cycle')
      end
      Legion::Settings.with_overlay(gaia: { knowledge: { promotion_agenda_limit: 0 } }) do
        expect(promotion(result: agenda)).to include(skip: true)
      end
    end

    it 'does not promote noncompleted phases, malformed rows or unrecognized summary sources' do
      [:failed, 'failed', :partial, :skipped, :deferred, :unavailable, :no_result, :unknown].each do |status|
        expect(promotion(result: agenda.merge(status: status))).to include(skip: true)
      end
      [{ success: false }, { error: 'failure' }, { meaningful: false }, { source: :other }].each do |override|
        expect(promotion(result: agenda.merge(override))).to include(skip: true)
      end
      item = agenda.fetch(:agenda).first
      malformed = [nil, {}, [], 3, '  '].map { |text| item.merge(summary: text) }
      malformed.push(item.merge(status: :failed), item.merge(source: :other), { question: { data: 23 } }, 23)
      malformed << item.merge(metadata: item[:metadata].merge(context: { private: true }))
      malformed << item.merge(metadata: item[:metadata].merge(domain_tags: [:partner]))
      malformed << item.merge(metadata: { domain: :general })
      malformed << item.merge(metadata: item[:metadata].except(:domain))
      malformed << item.merge(metadata: item[:metadata].merge(domain: :private))
      malformed.each do |row|
        expect(promotion(result: agenda.merge(agenda: [row]))).to include(skip: true)
      end
    end

    it 'withholds mixed partner agendas and protected signals before narration and promotion' do
      first = agenda.fetch(:agenda).first
      sensitive = first.merge(metadata: first[:metadata].merge(domain: :partner))
      combined = agenda.merge(agenda: [first, sensitive])
      expect(promotion(result: combined)).to include(reason: :private_promotion_unsupported)
      state = { prior_results: { agenda_formation: combined } }
      expect(wiring::PHASE_ARGS.fetch(:dream_narration).call(**state)).to include(reason: :private_generation)
      [{ identity: person }, { signals: [{ metadata: { domain: :partner } }] },
       { signals: [{ metadata: { context: { private: true } } }] },
       { signals: [{ metadata: { domain_tags: [:partner] } }] },
       { signals: [{ context: { domain: 'owner:reader' } }] }].each do |context|
        expect(promotion(result: agenda, **context)).to include(reason: :private_promotion_unsupported)
      end
    end
  end

  it 'rejects a failed, malformed or absent valence and ignores unsupported arousal' do
    wiring = Legion::Gaia::PhaseWiring
    sample = { urgency: 1.0, novelty: 1.0, importance: 1.0, familiarity: 0.0 }
    failed = { status: :failed, valence: sample }
    partial = { status: :completed, valence: sample.except(:urgency) }
    [nil, failed, partial].each do |value|
      expect(wiring.collect_valences(prior_results: { emotional_evaluation: value })).to eq([])
    end
    state = wiring.build_cognitive_state(prior_results: { gut_instinct: { reliable: false, arousal: 1.0 } })
    expect(state.dig(:emotion, :arousal)).to eq(0.0)
  end
end
