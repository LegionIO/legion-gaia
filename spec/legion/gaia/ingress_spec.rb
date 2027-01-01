# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia, 'input receipts' do
  include_context 'a verified GAIA partnership'

  let(:turn) do
    { identity: person, conversation_id: 'thread', exchange_id: 'action-1', content: 'The orchard gates are open.',
      project: 'north', event_key: Digest::SHA256.hexdigest('first action') }
  end
  let(:human) do
    Legion::Gaia::InputFrame.new(content: turn[:content], channel_id: :api, principal_id: person,
                                 metadata: turn.slice(:conversation_id, :exchange_id).merge(source_type: :human_direct))
  end

  it 'admits positional and named frames through the same single interpretation and commit path' do
    second = human.with(id: 'second-frame', metadata: human.metadata.merge(exchange_id: 'action-2'))
    [human, second].each do |frame|
      expect(described_class).to receive(:understand_frame).with(frame: frame, previous_response: nil, history: nil)
                                                           .once.and_call_original
      expect(described_class).to receive(:commit_input).with(hash_including(input_frame: frame)).once.and_call_original
    end
    expect(described_class.ingest(human)).to include(ingested: true, observed: true)
    expect(described_class.ingest(input_frame: second)).to include(ingested: true, observed: true)
    expect(report[:observations]).to eq(2)
    expect(described_class.sensory_buffer.size).to eq(2)
  end

  it 'rejects missing, nil, ambiguous and excess frames before validation or any input effect' do
    expect(Legion::Gaia::Settings).not_to receive(:validate!)
    expect(described_class).not_to receive(:understand_frame)
    expect(described_class).not_to receive(:commit_input)
    calls = [-> { described_class.ingest }, -> { described_class.ingest(nil) },
             -> { described_class.ingest(input_frame: nil) },
             -> { described_class.ingest(human, input_frame: human) },
             -> { described_class.ingest(human, input_frame: nil) },
             -> { described_class.ingest(human, human) }]
    calls.each { |call| expect(&call).to raise_error(ArgumentError) }
    expect(described_class.sensory_buffer).to be_empty
    expect(Legion::Data::Model::Local::Gaia::Observation.on(database: db).count).to eq(0)
  end

  it 'records a neutral turn without claiming model interpretation or inventing a preference' do
    result = described_class.observe_turn(**turn)
    expect(result).to include(status: :accepted, ingested: true, learned: false, observed: true,
                              interpreted: false, evidence_changes: [])
    expect(described_class.sensory_buffer.size).to eq(1)
    expect(report(project: 'north')).to include(observations: 1, concepts: [], preferences: {})
  end

  it 'reports an ineligible contact separately from a new fact, even with a durable interaction trace' do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    expect(Legion::LLM).not_to receive(:structured)
    expect(Legion::LLM).not_to receive(:chat)
    request = turn.merge(content: "> Project meeting notes\n> Review the garden plan.")
    result = described_class.observe_turn(**request)
    expect(result).to include(status: :accepted, observed: true, learned: false, interpreted: false,
                              interpretation_status: :ineligible, evidence_changes: [],
                              interaction_trace: include(stored: true, durable: true))
    expect(described_class.heartbeat.dig(:individuality, :recorded)).to be(true)
    restart
    expect(report(project: 'north')).to include(observations: 1, preferences: {}, concepts: [], hypotheses: [])
    expect(described_class.observe_turn(**request)).to include(observed: false, learned: false,
                                                               reason: :duplicate, same_turn: true,
                                                               context_key: result[:context_key])
  end

  it 'distinguishes a completed neutral interpretation from committed preference evidence' do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    empty = { domain: 'general', topic: '', cues: [], relevant_ids: [], preferences: [], signals: [], concepts: [],
              direction: { check: '', countercheck: '', evidence: '', ref: '' } }
    allow(Legion::LLM).to receive(:chat).and_return(narration(text: Legion::JSON.dump(empty)))
    result = described_class.observe_turn(**turn.except(:event_key))
    expect(result).to include(observed: true, interpreted: true, learned: false, evidence_changes: [])
    style = turn.except(:event_key).merge(exchange_id: 'style', content: 'For this repo, I prefer detailed answers.')
    changed = described_class.observe_turn(**style)
    expect(changed).to include(observed: true, learned: true, evidence_changes: include(:preferences))
    expect(changed[:context_key]).to eq(result[:context_key])
    expect(report(project: 'north')).to include(observations: 2, preferences: { 'verbosity' => 'detailed' })
  end

  it 'rejects missing or display-only attribution before any personal or buffer change' do
    [nil, 'display'].each do |identity|
      frame = human.with(principal_id: nil, auth_context: { identity: identity })
      expect(described_class.ingest(input_frame: frame))
        .to include(ingested: false, learned: false, reason: :unattributed_identity)
    end
    expect(Legion::Gaia::BondRegistry.entry(identity: 'display')).to be_nil
    expect(described_class.partner_observations).to be_empty
    expect(described_class.sensory_buffer).to be_empty
    expect(Legion::Data::Model::Local::Gaia::Observation.on(database: db).count).to eq(0)
  end

  it 'checks the original source flags before interpretation, queuing, replay proof or learning' do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    expect(Legion::LLM).not_to receive(:structured)
    expect(Legion::LLM).not_to receive(:chat)
    flags = [{ private: true }, { gaia_private: true }, { incognito: true }, { access_scope: 'PRIVATE' },
             { access_scope: :team }, { access_scope: :local }, { generated: true }, { role: :assistant },
             { quoted: true }, { internal: true }, { sensitive: true }, { source: :service }, { replayed: true },
             { regenerated: true }, { regeneration: true }, { regenerate: true }]
    flags.each do |flag|
      expect(described_class.excluded_turn?(metadata: flag)).to be(true)
      expect(described_class.excluded_turn?(metadata: flag.transform_keys(&:to_s))).to be(true)
      nested = { private: false, metadata: flag }
      observation = described_class.observe_turn(**turn, **nested)
      expect(observation).to include(ingested: false, learned: false, observed: false)
      frame = human.with(metadata: human.metadata.merge(nested))
      expect(described_class.ingest(input_frame: frame)).to include(ingested: false, learned: false, reason: :excluded)
    end
    expect(described_class.sensory_buffer).to be_empty
    expect(described_class.partner_observations).to be_empty
    expect(Legion::Data::Model::Local::Gaia::Observation.on(database: db).count).to eq(0)
    expect(described_class.excluded_turn?(metadata: { role: 'user', private: false })).to be(false)
  end

  it 'does not downgrade a failed or missing commit to a buffered signal' do
    active = described_class.mind
    allow(active).to receive(:observe).and_return(nil, {}, { recorded: false }, { recorded: 'yes' })
    4.times do
      expect(described_class.ingest(input_frame: human)).to include(ingested: false, learned: false,
                                                                    reason: :not_recorded)
    end
    allow(active).to receive(:observe).and_raise(Sequel::Error, 'offline')
    expect(described_class.observe_turn(**turn))
      .to include(ingested: false, observed: false, learned: false, reason: :storage_unavailable)
    expect(Legion::Gaia::BondRegistry.entry(identity: person)).to be_nil
    expect(described_class.partner_observations).to be_empty
    expect(described_class.sensory_buffer).to be_empty
    allow(active).to receive(:observe).and_call_original
    expect(described_class.ingest(input_frame: human)).to include(ingested: true, observed: true, learned: false,
                                                                  buffer_depth: 1)
  end

  it 'accepts ambient and non-text signals without personal reinforcement or human credit' do
    ambient = Legion::Gaia::InputFrame.new(content: 'heartbeat', channel_id: :cli)
    [ambient, human.with(content_type: :binary)].each do |frame|
      expect(described_class.ingest(input_frame: frame)).to include(ingested: true, observed: false,
                                                                    learned: false, status: :signal_only)
    end
    expect(described_class.sensory_buffer.size).to eq(2)
    expect(Legion::Gaia::BondRegistry.entry(identity: person)).to be_nil
    expect(described_class.partner_observations).to be_empty
    expect(report).to include(available: false)
  end

  it 'keeps a non-text signal from claiming an earlier text observation with the same exchange ID' do
    expect(described_class.ingest(input_frame: human)).to include(observed: true, learned: false)
    described_class.sensory_buffer.drain
    attachment = human.with(id: 'attachment', content_type: :file, content: 'notes.txt')
    expect(described_class.ingest(input_frame: attachment)).to include(status: :signal_only, learned: false)
    signals = described_class.sensory_buffer.drain
    expect(described_class.identity_check(identity: person, signals: signals, prior_results: {}))
      .to include(status: :skipped, reason: :no_observations)
    expect(report[:observations]).to eq(1)
  end

  it 'does not bypass human admission when a serialized frame carries string labels' do
    inbound = human.with(content_type: 'text', metadata: human.metadata.merge(source_type: 'human_direct'))
    expect(described_class.ingest(input_frame: inbound.with(principal_id: nil)))
      .to include(ingested: false, learned: false, reason: :unattributed_identity)
    expect(described_class.ingest(input_frame: inbound)).to include(ingested: true, observed: true, learned: false)
    expect(described_class.ingest(input_frame: human)).to include(ingested: false, learned: false, reason: :duplicate)
    expect(described_class.sensory_buffer.drain).to contain_exactly(include(source_type: :human_direct))
  end

  it 'accepts native Teams and Slack subjects once through their existing scoped channel identities' do
    teams = Legion::Gaia::Channels::TeamsAdapter.new(app_id: 'fixture').translate_inbound(
      raw_input: { id: 'event', type: 'message', text: 'Hello', from: { id: 'actor', aadObjectId: 'reader' },
                   conversation: { id: 'room', tenantId: 'team' }, channelData: { tenant: { id: 'team' } } }
    )
    slack = Legion::Gaia::Channels::SlackAdapter.new.translate_inbound(
      raw_input: { team_id: 'team', event: { channel: 'room', user: 'reader', ts: 'event', text: 'Hello' } }
    )
    { 'teams:team:reader' => teams, 'slack:team:reader' => slack }.each do |owner, frame|
      expect(described_class.ingest(input_frame: frame)).to include(ingested: true, observed: true, learned: false,
                                                                    evidence_changes: [])
      expect(described_class.ingest(input_frame: frame)).to include(ingested: false, learned: false, reason: :duplicate)
      expect(report(user: owner)).to include(observations: 1)
    end
    expect(described_class.sensory_buffer.size).to eq(2)
  end

  it 'proves an exact retry after restart without giving a second observation, reinforcement or signal' do
    original = described_class.observe_turn(**turn)
    expect(original).to include(observed: true, context_key: a_string_matching(/\A[0-9a-f]{64}\z/))
    restart
    expect(described_class.observe_turn(**turn)).to include(observed: false, ingested: false, learned: false,
                                                            reason: :duplicate, same_turn: true,
                                                            context_key: original[:context_key])
    [{ content: 'Changed request' }, { project: 'south' }, { project: nil }, { conversation_id: 'other' },
     { exchange_id: 'other' }, { event_key: 'b' * 64 }, { event_key: nil }].each do |change|
      rejected = described_class.observe_turn(**turn, **change)
      expect(rejected).to include(ingested: false, learned: false, observed: false, reason: :duplicate)
      expect(rejected.keys).not_to include(:same_turn, :context_key)
    end
    expect(described_class.sensory_buffer).to be_empty
    expect(described_class.partner_observations).to be_empty
    expect(report(project: 'north')[:observations]).to eq(1)
    expect(described_class.observe_turn(**turn, identity: 'other')).to include(observed: true)
    expect(described_class.observe_turn(**turn, exchange_id: 'action-2',
                                                event_key: 'c' * 64)).to include(observed: true)
    expect(report(project: 'north')[:observations]).to eq(2)
    stored = Legion::Data::Model::Local::Gaia::Observation.on(database: db).select_map(:event_key)
    expect(stored).to all(match(/\A[0-9a-f]{64}\z/))
    expect(stored).not_to include(turn[:event_key])
  end
end
