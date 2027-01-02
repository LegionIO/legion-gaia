# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/apollo/runners/knowledge'
require 'legion/extensions/agentic/language/narrator'
require 'legion/extensions/agentic/self/reflection'

RSpec.describe Legion::Gaia, 'dream continuity' do
  include_context 'a verified GAIA partnership'

  let(:prompts) { [] }
  let(:replies) { [] }
  let(:pending) { [] }
  let(:other) { 'reader-2' }

  before do
    allow(Legion::LLM).to receive(:chat) do |system:, caller:, message: nil, messages: nil, **|
      expect(system).to include('dream journal')
      expect(caller).to include(extension: 'lex-agentic-language')
      expect(db.in_transaction?).to be(false)
      prompt = narrator_prompt(message:, messages:)
      prompts << Legion::JSON.load(prompt)
      pending.shift&.call
      narration(text: replies.shift)
    end
  end

  def dream(user: person, force: true, **)
    described_class.registry.tick_host_for(identity: user).set_mode(mode: :dormant_active) if force
    allow(Legion::LLM).to receive(:started?).and_return(true)
    described_class.heartbeat
  ensure
    allow(Legion::LLM).to receive(:started?).and_return(false)
  end

  it 'reaches the normal dream clock after a real human tick, without replaying the turn or forcing a mode' do
    now = Time.now.utc
    allow(Time).to receive(:now) { now }
    turn = 'For releases, always check rollback first.'
    active = submit(text: turn)
    expect(active).to include(identity: person, mode: :full_active)
    expect(active.dig(:results, :procedural_check)).to include(scope: :installation, status: :completed)
    expect(active.dig(:results, :procedural_check).keys & %i[identity context_key principal_id]).to be_empty
    expect(described_class.heartbeat).to include(identity: nil)
    now += Legion::Settings[:extensions][:tick][:active_timeout]
    expect(described_class.heartbeat).to include(identity: person, mode: :sentinel)
    expect(described_class.heartbeat).to include(identity: nil)
    now += Legion::Settings[:extensions][:tick][:sentinel_to_dream_threshold]
    replies << 'I want to see what the old reader makes of a new record.'
    result = dream(force: false)
    expect(result).to include(identity: person, conversation_id: nil, scheduled_mode: :dormant_active, mode: :dormant)
    expect(result[:phases_scheduled]).to include(:dream_narration)
    expect(result[:phases_scheduled]).not_to include(:procedural_check)
    host = described_class.registry.tick_host_for(identity: person)
    expect(host.tick_status).to include(last_dream_completed_at: now, last_dream_deferred_at: nil)
    expect(host.acknowledge_dream!(tick_number: result.fetch(:tick_number))).to eq(success: false, reason: :stale_dream)
    expect(result.dig(:results, :knowledge_promotion, :reason)).to eq(:private_promotion_unsupported)
    expect(result.dig(:results, :dream_reflection)).to include(source: :mechanical)
    expect(result.dig(:results, :dream_narration)).to include(source: :llm)
    expect(prompts.first.dig(:current, :questions).first).to include('rollback')
    expect(prompts.first.dig(:current, :next_checks).first).to include('previous reader')
    body = Legion::JSON.dump(prompts)
    [person, turn, 'elapsed_ms'].each { |item| expect(body).not_to include(item) }
    expect(described_class.heartbeat).to include(identity: nil)
    expect(report[:observations]).to eq(1)
    expect(prompts.size).to eq(1)
  end

  it 'isolates two people sharing conversation and exchange IDs across alternating idle cycles' do
    submit(text: 'For releases, always check rollback first.', id: 'same')
    submit(text: 'For releases, always check upgrade first.', id: 'same', user: other)
    replies.push('An old reader might reject the new format.', 'The upgrade needs an old record.',
                 'Try a mixed release.')
    expect(dream[:identity]).to eq(person)
    first_host = described_class.registry.tick_host_for(identity: person)
    other_host = described_class.registry.tick_host_for(identity: other)
    expect(first_host.idle_clock[:last_dream_completed_at]).to be_an(Integer)
    expect(other_host.idle_clock[:last_dream_completed_at]).to be_nil
    expect(dream(user: other)[:identity]).to eq(other)
    expect(other_host.idle_clock[:last_dream_completed_at]).to be_an(Integer)
    expect(dream[:identity]).to eq(person)
    expect(prompts.map do |data|
      data[:previous_narrations]
    end).to eq([[], [], ['An old reader might reject the new format.']])
    expect(Legion::JSON.dump(prompts[1])).to include('upgrade')
    expect(Legion::JSON.dump(prompts[1])).not_to include('rollback')
    expect(Legion::JSON.dump(prompts[2])).not_to include('upgrade')
    expect(described_class.registry.tick_result_for(identity: nil, conversation_id: nil)).to be_nil
  end

  it 'checks the last relevant verified outcome without treating proposed work as completed' do
    submit(text: 'For releases, always check rollback first.')
    described_class.record_method_outcome(identity: person, task: task, focus: 'rollback',
                                          method: 'fixture_replay', success: false, evidence_id: 'example-1',
                                          source: 'verified', verified: true)
    dream
    expect(prompts.first.dig(:current,
                             :outcomes)).to contain_exactly(a_string_including('fixture', 'missed', 'rollback'))
    expect(prompts.first.dig(:current, :next_checks)).to contain_exactly(a_string_including('previous reader'))
  end

  it 'loads only the active project and keeps instance history separate' do
    submit(text: 'For releases, always check rollback first.', project: 'blue')
    replies << 'The previous reader may not know this record.'
    dream
    submit(text: 'For releases, always check upgrade first.', project: 'green')
    dream
    expect(prompts.last[:previous_narrations]).to be_empty
    expect(Legion::JSON.dump(prompts.last)).not_to include('rollback')
    restart(id: 'another-agent')
    submit(text: 'For releases, always check upgrade first.', project: 'blue')
    dream
    expect(prompts.last[:previous_narrations]).to be_empty
    expect(Legion::JSON.dump(prompts.last)).not_to include('rollback')
    expect(prompts.size).to eq(3)
  end

  it 'recovers different checks after two agents restart with the same person and new question' do
    histories = { agent => 'rollback', 'another-agent' => 'upgrade' }
    histories.each do |id, focus|
      restart(id: id)
      submit(text: "For releases, always check #{focus} first.")

      restart(id: id)
      submit(text: 'Can we ship?', id: 'identical-input')
      expect(described_class.decide(identity: person, task: task)[:focus]).to eq(focus)
      dream
      expect(prompts.last[:previous_narrations]).to be_empty
      expect(prompts.last.dig(:current, :questions).first).to include(focus)
    end
    expect(prompts.first.dig(:current, :next_checks)).not_to eq(prompts.last.dig(:current, :next_checks))
  end

  it 'resumes each learned project for two people without replaying a signal or sharing clocks' do
    now = Time.now.utc
    allow(Time).to receive(:now) { now }
    submit(text: 'For releases, always check rollback first.', project: 'blue')
    submit(text: 'For releases, always check upgrade first.', project: 'green', id: 'same')
    now += 10
    submit(text: 'For releases, always check rollback first.', user: other, project: 'green', id: 'same')
    restart(id: 'another-agent')
    timing = Legion::Settings[:extensions][:tick]
    now += timing[:active_timeout] - 10
    expect(described_class.heartbeat[:identity]).to be_nil
    restart
    expect(described_class.sensory_buffer).to be_empty
    4.times { described_class.heartbeat }
    expect(described_class.registry.tick_host_for(identity: person).tick_status[:mode]).to eq(:sentinel)
    expect(described_class.registry.tick_host_for(identity: other).tick_status[:mode]).to eq(:full_active)
    now += 10
    2.times { described_class.heartbeat }
    now += timing[:sentinel_to_dream_threshold]
    replies.push('Check the previous reader against a current record.',
                 'Compare both readers on the same fixture.',
                 'Test the new reader against an older record.')
    reviewed = 4.times.filter_map do
      result = dream(force: false)
      next unless result[:identity]

      expect(result.dig(:results, :dream_narration, :success)).to be(true)
      expect(result.dig(:results, :dream_narration, :source)).to eq(:llm)
      expect(prompts.last[:previous_narrations]).to be_empty
      checks = %w[upgrade rollback].select { |focus| Legion::JSON.dump(prompts.last).include?(focus) }
      expect(checks.size).to eq(1)
      [result[:identity], checks.first]
    end
    expect(reviewed).to contain_exactly([person, 'rollback'], [person, 'upgrade'], [other, 'rollback'])
    expect(prompts.size).to eq(3)
    restart
    4.times { expect(described_class.heartbeat[:identity]).to be_nil }
    store = Legion::Gaia::Mind::Store.new(database: db, agent_id: agent)
    [[person, 'blue'], [person, 'green'], [other, 'green']].each do |id, project|
      key = store.digest(parts: ['project', project])
      clock = described_class.registry.tick_host_for(identity: id, context_key: key).idle_clock
      expect(clock).to include(last_dream_completed_at: an_instance_of(Integer), last_dream_deferred_at: nil)
    end
    expect(report(user: person)[:observations]).to eq(2)
    expect(report(user: other)[:observations]).to eq(1)
  end

  it 'abandons an in-flight narration when input arrives and leaves no stale journal entry' do
    submit(text: 'For releases, always check rollback first.')
    pending << lambda do
      described_class.sensory_buffer.push(signal: { source_type: :ambient, value: 'a new event' })
    end
    replies << 'This answer became stale.'
    expect(dream).to eq(status: :skipped, reason: :stale_dream)
    expect(described_class.registry.tick_host_for(identity: person).idle_clock)
      .to include(last_dream_completed_at: nil, last_dream_deferred_at: an_instance_of(Integer))
    expect(described_class.heartbeat[:identity]).to be_nil
    dream
    expect(prompts.last[:previous_narrations]).to be_empty
  end

  it 'keeps a narration deferred when the scoped journal is disabled before the append' do
    submit(text: 'For releases, always check rollback first.')
    replies << 'Try reading an old record.'
    Legion::Settings.with_overlay(extensions: { agentic: { language: { narrator: { max_journal_size: 0 } } } }) do
      expect(dream.dig(:results, :dream_narration)).to include(success: false, status: :deferred,
                                                               reason: :uncommitted_journal)
    end
    expect(described_class.registry.tick_host_for(identity: person).idle_clock)
      .to include(last_dream_completed_at: nil, last_dream_deferred_at: an_instance_of(Integer))
  end

  it 'retains Tick’s backoff after an interrupted dream and propagates the original error' do
    now = Time.now.utc
    allow(Time).to receive(:now) { now }
    submit(text: 'For releases, always check rollback first.')
    timing = Legion::Settings[:extensions][:tick]
    now += timing[:active_timeout]
    expect(described_class.heartbeat[:mode]).to eq(:sentinel)
    now += timing[:sentinel_to_dream_threshold]
    failure = IOError.new('interrupted phase')
    registry = described_class.registry
    handlers = registry.phase_handlers_for(identity: person).merge(memory_audit: ->(**) { raise failure })
    allow(registry).to receive(:phase_handlers_for).with(identity: person).and_return(handlers)
    expect { dream(force: false) }.to(raise_error { |error| expect(error).to equal(failure) })
    restart
    expect(described_class.heartbeat[:identity]).to be_nil
    clock = described_class.registry.tick_host_for(identity: person).idle_clock
    expect(clock[:last_dream_deferred_at]).to be_an(Integer)
    expect(prompts).to be_empty
  end

  it 'ignores obsolete project keys and revoked owners when recovering clocks' do
    submit(text: 'For releases, always check rollback first.', project: 'blue')
    submit(text: 'For releases, always check upgrade first.', user: other)
    store = Legion::Gaia::Mind::Store.new(database: db, agent_id: agent)
    store.update(identity: person) do |state, _|
      state.fetch(:idle_schedule)[:context_key] = 'f' * 64
      { recorded: true }
    end
    expect(Legion::Gaia::BondRegistry.persist_lifecycle(identity: other, state: :revoked,
                                                        store: Legion::Apollo::Local)).to be(true)
    restart
    expect(described_class.heartbeat[:identity]).to be_nil
    [person, other].each { |id| expect(described_class.registry.tick_host_for(identity: id).idle_clock).to be_nil }
  end

  it 'keeps the hosted learning switches and erasure effective on idle ticks' do
    submit(text: 'For releases, always check rollback first.')
    Legion::Settings.with_overlay(gaia: { learning: { understand_conversations: false } }) { dream }
    Legion::Settings.with_overlay(gaia: { learning: { prepare_on_idle: false } }) { dream }
    described_class.registry.erase_identity!(identity: person)
    expect(described_class.heartbeat[:identity]).to be_nil
    expect(prompts).to be_empty
  end

  it 'allows completed public summaries and keeps raw traces, IDs, failed phases and private conflicts out' do
    results = {
      memory_audit: { traces: [{ trace_id: 'trace-x',
                                 content_payload: { summary: 'Migration failed on read.', text: 'raw' } }] },
      agenda_formation: { agenda: [{ summary: 'Which reader rejected the record?' }] },
      contradiction_resolution: { status: :failed, conflicts: [{ description: 'failed attempt' }] }
    }
    args = Legion::Gaia::PhaseWiring::PHASE_ARGS.fetch(:dream_reflection)
    expect(args.call(prior_results: results).fetch(:dream_results)).to eq(
      evidence: { questions: ['Which reader rejected the record?'], memories: ['Migration failed on read.'] }
    )
    results[:contradiction_resolution] = { conflicts: [{ description: 'private', private: true }] }
    expect(args.call(prior_results: results)).to include(skip: true, reason: :private_generation)
  end

  it 'passes the same packed source occurrences to reflection and narration by field and text' do
    evidence = { questions: ['  Which reader rejected the record?  ', 'Which revision was used?'],
                 next_checks: ['Which reader rejected the record?'] }
    raw = [
      { field: :questions, text: evidence[:questions].first, origins: [{ id: 'question-origin' }] },
      { field: :questions, text: evidence[:questions].last, origins: [{ id: 'omitted-origin' }] },
      { field: :next_checks, text: evidence[:next_checks].first, origins: [{ id: 'check-origin' }] }
    ]
    Legion::Settings.with_overlay(extensions: { agentic: { language: { narrator: { dream_item_limit: 1 } } } }) do
      packed = Legion::Extensions::Agentic::Language::Helpers::Dream.project(
        tick_results: {}, evidence: evidence, source_occurrences: raw, include_sources: true
      )
      dream = { identity: 'reader', scope: 'scope', evidence: evidence, source_occurrences: raw,
                packed_source_occurrences: packed[:source_occurrences] }
      context = { identity: 'reader', signals: [], partner_observations: [], dream: dream }
      reflection = Legion::Gaia::PhaseWiring::PHASE_ARGS.fetch(:dream_reflection).call(**context)
      expect(reflection.dig(:dream_results, :source_occurrences)).to eq(packed[:source_occurrences])
      expect(reflection.dig(:dream_results, :evidence)).to eq(packed[:current])
      expect(packed[:source_occurrences]).not_to include(hash_including(origins: [{ id: 'omitted-origin' }]))

      selection = { dream_reflection: { source: :mechanical, proposal: { field: :questions, index: 0 } } }
      narration = Legion::Gaia::PhaseWiring::PHASE_ARGS.fetch(:dream_narration).call(**context,
prior_results: selection)
      expect(narration[:source_occurrences]).to eq(packed[:source_occurrences])
      expect(narration.dig(:cognitive_state, :selected_occurrence)).to eq(
        field: :questions, text: 'Which reader rejected the record?', origins: [{ id: 'question-origin' }]
      )
      expect(narration[:source_occurrences]).to include(
        field: :next_checks, text: 'Which reader rejected the record?', origins: [{ id: 'check-origin' }]
      )
    end
  end
end
