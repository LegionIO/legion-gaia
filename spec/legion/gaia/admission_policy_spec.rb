# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'live personal access' do
  include_context 'a verified GAIA partnership'

  let(:turn) { { identity: person, conversation_id: 'thread', exchange_id: 'one', content: 'I prefer short answers.' } }
  let(:human) { { requested_by: { type: :human, principal_id: person } } }
  let(:event) { { caller: human, routing: { provider: 'local' }, tools_used: [{ name: 'review' }] } }
  let(:observer) { Legion::Gaia::AuditObserver.instance }
  let(:sources) { Legion::Extensions::Knowledge::Helpers::ApprovedSources }

  def without(capability, &)
    Legion::Settings.with_overlay(extensions: { extinction: { blocked_at: { capability => 0 } } }, &)
  end

  it 'binds Memory checkpoints to the live boot and suspends them with learning' do
    scope = described_class.memory_snapshot_scope
    expect(scope).to include(agent_id: described_class.agent_id)
    expect(scope).to be_frozen
    expect(scope.fetch(:generation)).to be_frozen
    expect(described_class.memory_snapshot_scope[:generation]).to equal(scope[:generation])
    %i[read learn].each do |capability|
      without(capability) { expect(described_class.memory_snapshot_scope).to be_nil }
    end
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
      expect(described_class.memory_snapshot_scope).to be_nil
    end
    restart
    active = described_class.memory_snapshot_scope
    expect(active[:agent_id]).to eq(scope[:agent_id])
    expect(active[:generation]).not_to equal(scope[:generation])
    described_class.shutdown
    expect(described_class.memory_snapshot_scope).to be_nil
  end

  it 'checks read and learn policy before any interpretation, admission or personal write' do
    active = described_class.mind
    allow(Legion::LLM).to receive(:started?).and_return(true)
    expect(Legion::LLM).not_to receive(:structured)
    expect(sources).not_to receive(:current)
    %i[read learn].each do |permission|
      without(permission) do
        expect(described_class.status).to include(learning_ready: false)
        expect(described_class.observe_turn(**turn)).to include(ingested: false, reason: :contained)
        expect(described_class.observe_from_pipeline(caller: human, exchange_id: 'one')).to include(observed: false)
        expect(observer.process_event(event: event)).to include(observed: false)
        expect(active.bootstrap_owner(identity: person)).to include(success: false)
        expect(active.observe(**turn)).to include(recorded: false)
        expect(described_class.heartbeat).to include(error: :contained)
      end
    end
    expect(described_class.sensory_buffer).to be_empty
    expect(report).to include(available: false)
    expect(observer.user_preferences(identity: person)).to be_empty
  end

  it 'withholds cached and durable owner data after a policy change or another boot' do
    active = described_class.mind
    expect(described_class.observe_turn(**turn)).to include(observed: true)
    observer.process_event(event: event)
    expect(observer.user_preferences(identity: person)).to include(count: 1)
    without(:read) do
      expect(described_class.mind).to be_nil
      expect(active.report(identity: person)).to include(available: false)
      expect(active.guidance(identity: person, conversation_id: 'thread', exchange_id: 'one')).to be_empty
      expect(described_class.tick_result_for(identity: person, conversation_id: 'thread')).to be_nil
      expect(described_class.calibration_runner_for(identity: person)).to be_nil
      expect(observer.learned_data_for(identity: person)).to eq(routing_preference: nil, tool_predictions: {})
      expect(observer.tool_patterns_for(identity: person)).to be_empty
      expect(described_class.status.dig(:coldstart, :firmware_loaded)).to be(false)
    end
    expect(report).to include(observations: 1)
    restart
    expect(active.report(identity: person)).to include(available: false)
    expect(active.observe(**turn, exchange_id: 'stale')).to include(recorded: false)
    expect(report).to include(observations: 1)
  end

  it 'keeps the direct typed path when reasoning is unavailable' do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    expect(Legion::LLM).not_to receive(:structured)
    without(:reason) do
      expect(described_class.observe_turn(**turn)).to include(observed: true, interpreted: false)
      expect(report[:preferences]).to include('verbosity' => 'concise')
    end
  end

  it 'does not consult personal draft evidence while the host lacks any required permission' do
    draft = { conversation_id: 'thread', context_key: 'global', length_tokens: 40 }
    expect(Legion::Gaia::BehavioralSynapse).not_to receive(:for)
    expect(Legion::Gaia::ResponseAttribution).not_to receive(:corrections_for)
    %i[read learn reason].each do |permission|
      without(permission) do
        expect(Legion::Gaia::Gut.check(identity: person, draft_stats: draft)).to be_nil
      end
    end
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
      expect(Legion::Gaia::Gut.check(identity: person, draft_stats: draft)).to be_nil
    end
  end

  it 'enforces a local owner correction for an authorized hosted draft' do
    Legion::Gaia::BehavioralSynapse.crystallize(identity: person, domain: 'verbosity', origin: 'explicit',
                                                directive: { budget_ratio: 0.5 }, evidence_trace_ids: ['review'])
    draft = { length_tokens: 300, baseline_tokens: 400, conversation_id: 'thread', context_key: 'global' }
    expect(Legion::Gaia::Gut.check(identity: person, draft_stats: draft))
      .to include(conflict: true, violated_trace_ids: ['review'])
    expect(Legion::Gaia::Gut.check(identity: 'other', draft_stats: draft)).to eq(conflict: false)
  end

  it 'never asks Mesh to resolve owner tendencies while that effect is denied' do
    expect(described_class.observe_turn(**turn)).to include(observed: true)
    expect(Legion::Extensions::Mesh::Helpers::PreferenceProfile).not_to receive(:effective_preferences)
    without(:mesh) do
      expect(report[:preferences]).to include('verbosity' => 'concise')
      expect(report.dig(:bootstrap, :preferences)).to eq(0)
    end
  end

  it 'rejects a service principal even if the frame also claims human text' do
    frame = Legion::Gaia::InputFrame.new(content: turn[:content], principal_id: person, channel_id: :api,
                                         auth_context: { type: :service }, metadata: { source_type: :human_direct })
    allow(Legion::LLM).to receive(:started?).and_return(true)
    expect(Legion::LLM).not_to receive(:structured)
    expect(described_class.ingest(input_frame: frame)).to include(ingested: false, reason: :unattributed_identity)
    expect(report).to include(available: false)
  end

  it 'refuses a changed local connection until a fresh lifecycle binding is established' do
    other = Sequel.sqlite
    allow(Legion::Data::Local).to receive(:connection).and_return(other)
    expect(described_class.memory_snapshot_scope).to be_nil
    expect(described_class.refresh_bootstrap).to include(success: false, reason: :storage_unavailable)
    expect(described_class.bootstrap_scope(identity: person)).to be_nil
    expect(described_class.observe_turn(**turn)).to include(observed: false, reason: :storage_unavailable)
    expect(other.tables).to be_empty
  ensure
    allow(Legion::Data::Local).to receive(:connection).and_return(db)
    other&.disconnect
  end
end
