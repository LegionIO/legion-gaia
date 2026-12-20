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
    allow(Legion::LLM).to receive(:chat) do |message:, system:, caller:, **|
      expect(system).to include('dream journal')
      expect(caller).to include(extension: 'lex-agentic-language')
      expect(db.in_transaction?).to be(false)
      expect(Legion::Gaia::TrackerPersistence.write_lock.mon_owned?).to be(false)
      prompts << Legion::JSON.load(message)
      pending.shift&.call
      double(message: { content: replies.shift })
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
    expect(submit(text: turn)).to include(identity: person, mode: :full_active)
    expect(described_class.heartbeat).to include(identity: nil)
    now += Legion::Extensions::Tick.default_settings[:active_timeout]
    expect(described_class.heartbeat).to include(identity: person, mode: :sentinel)
    expect(described_class.heartbeat).to include(identity: nil)
    now += Legion::Extensions::Tick.default_settings[:sentinel_to_dream_threshold]
    replies << 'I want to see what the old reader makes of a new record.'
    result = dream(force: false)
    expect(result).to include(identity: person, conversation_id: nil)
    expect(result[:phases_scheduled]).to include(:dream_narration)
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
    expect(dream(user: other)[:identity]).to eq(other)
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
                                          method: 'fixture_replay', success: false, evidence_id: 'example-1')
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

  it 'abandons an in-flight narration when input arrives and leaves no stale journal entry' do
    submit(text: 'For releases, always check rollback first.')
    pending << lambda do
      described_class.sensory_buffer.push(signal: { source_type: :ambient, value: 'a new event' })
    end
    replies << 'This answer became stale.'
    expect(dream).to eq(status: :skipped, reason: :stale_dream)
    expect(described_class.heartbeat[:identity]).to be_nil
    dream
    expect(prompts.last[:previous_narrations]).to be_empty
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
end
