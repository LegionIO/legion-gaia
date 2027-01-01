# frozen_string_literal: true

require 'timeout'

RSpec.describe Legion::Gaia do
  let(:store) { double('PrivateStore', gaia_entries: { success: true, results: [] }, write_entry: { success: true }) }

  before do
    stub_const('Legion::Logging', logging_stub)
    Legion::Gaia::BondRegistry.reset!
    Legion::Gaia::BehavioralSynapse.reset!
    Legion::Gaia::ResponseAttribution.reset!
    allow(described_class).to receive(:apollo_local_store).and_return(store)
  end

  after do
    described_class.shutdown if described_class.started?
    Legion::Gaia::BondRegistry.reset!
    Legion::Gaia::BehavioralSynapse.reset!
    Legion::Gaia::ResponseAttribution.reset!
  end

  describe '.boot' do
    it 'loads independently of a partial API namespace and merges nested defaults without changing overrides' do
      stub_const('Legion::API', Module.new)
      configured = { channels: { teams: { app_id: 'example-app' } }, learning: { pursue_goals: false },
                     pipeline_observation: { max_tracked: -1 },
                     shutdown: { heartbeat_wait_timeout: Float::INFINITY, heartbeat_wait_log_interval: '0.25' } }
      original = Legion::Settings[:gaia]
      Legion::Settings.set_prop(:gaia, configured)
      Legion::Settings.merge_settings(:gaia, Legion::Gaia::Settings.default)
      described_class.boot
      current = Legion::Settings[:gaia]
      expect(current[:learning]).to include(pursue_goals: false, enabled: true)
      expect(current[:channels][:teams]).to include(app_id: 'example-app', enabled: false)
      expect(current[:shutdown]).to include(heartbeat_wait_timeout: 30.0, heartbeat_wait_log_interval: 0.25)
      expect(current[:pipeline_observation]).to eq(max_tracked: 10_000)
      expect(current[:connected]).to be(true)
      expect(configured[:learning]).to eq(pursue_goals: false)
      expect(configured).not_to have_key(:connected)
      described_class.shutdown
      expect(Legion::Settings[:gaia][:connected]).to be(false)
    ensure
      Legion::Settings.set_prop(:gaia, original)
    end

    it 'distinguishes invalid operator configuration from a programming error' do
      expect { described_class.boot(agent_id: 'anonymous') }.to raise_error(Legion::Gaia::InvalidAgentError)
      expect(described_class.started?).to be(false)
    end

    it 'starts GAIA and sets started? to true' do
      described_class.boot
      expect(described_class.started?).to be true
    end

    it 'keeps anonymous operation available while private lifecycle storage is unavailable' do
      allow(described_class).to receive(:apollo_local_store).and_return(nil)
      described_class.boot
      expect(described_class.status[:persistence_ready]).to be false
      private_frame = Legion::Gaia::InputFrame.new(content: 'private', channel_id: :cli,
                                                   auth_context: { principal_id: 'A' })
      public_frame = Legion::Gaia::InputFrame.new(content: 'public', channel_id: :cli)
      expect(described_class.ingest(input_frame: private_frame)[:ingested]).to be false
      expect(described_class.ingest(input_frame: public_frame)).to include(ingested: true, learned: false,
                                                                           status: :signal_only)
      expect(described_class.sensory_buffer.drain.map { |signal| signal[:value] }).to eq(['public'])
    end

    it 'does not accept a human text turn when local Mind storage is absent' do
      allow(Legion::Data::Local).to receive(:connected?).and_return(false)
      described_class.boot
      frame = Legion::Gaia::InputFrame.new(content: 'hello', channel_id: :api, principal_id: 'reader',
                                           metadata: { source_type: :human_direct, exchange_id: 'one' })
      expect(described_class.ingest(input_frame: frame)).to include(ingested: false, learned: false,
                                                                    reason: :storage_unavailable)
      expect(described_class.sensory_buffer).to be_empty
      expect(described_class.partner_observations).to be_empty
      expect(Legion::Gaia::BondRegistry.entry(identity: 'reader')).to be_nil
    end
  end

  describe '.shutdown' do
    it 'sets started? to false' do
      described_class.boot
      described_class.shutdown
      expect(described_class.started?).to be false
    end

    it 'clears sensory buffer and registry' do
      described_class.boot
      described_class.shutdown
      expect(described_class.sensory_buffer).to be_nil
      expect(described_class.registry).to be_nil
    end

    it 'waits for an in-flight heartbeat before reporting shutdown complete' do
      heartbeat_thread = nil
      release_heartbeat = nil
      shutdown_thread = nil
      described_class.boot
      registry = described_class.registry
      tick_host = instance_double('TickHost')
      heartbeat_entered = Queue.new
      release_heartbeat = Queue.new
      shutdown_completed = Queue.new

      allow(registry).to receive(:tick_host).and_return(tick_host)
      allow(registry).to receive(:phase_handlers).and_return({})
      allow(tick_host).to receive(:execute_tick) do
        heartbeat_entered << true
        release_heartbeat.pop
        { results: {} }
      end
      allow(tick_host).to receive(:last_tick_result=)

      heartbeat_thread = Thread.new { described_class.heartbeat }
      Timeout.timeout(2) { heartbeat_entered.pop }

      shutdown_thread = Thread.new do
        described_class.shutdown
        shutdown_completed << true
      end

      Timeout.timeout(2) { sleep 0.01 until described_class.shutting_down? }
      expect(shutdown_completed.empty?).to be true

      release_heartbeat << true
      heartbeat_thread.join
      shutdown_thread.join
      expect(shutdown_completed.empty?).to be false
    ensure
      release_heartbeat << true if release_heartbeat
      heartbeat_thread&.join(1)
      shutdown_thread&.join(1)
    end

    it 'continues shutdown after the heartbeat wait timeout expires' do
      heartbeat_thread = nil
      described_class.boot
      registry = described_class.registry
      tick_host = instance_double('TickHost')
      heartbeat_entered = Queue.new
      release_heartbeat = Queue.new

      allow(registry).to receive(:tick_host).and_return(tick_host)
      allow(registry).to receive(:phase_handlers).and_return({})
      allow(tick_host).to receive(:execute_tick) do
        heartbeat_entered << true
        release_heartbeat.pop
        { results: {} }
      end
      allow(tick_host).to receive(:last_tick_result=)

      heartbeat_thread = Thread.new { described_class.heartbeat }
      Timeout.timeout(2) { heartbeat_entered.pop }

      Legion::Settings.with_overlay(gaia: { shutdown: { heartbeat_wait_timeout: 0.01,
                                                        heartbeat_wait_log_interval: 0.01 } }) do
        expect { Timeout.timeout(1) { described_class.shutdown } }.not_to raise_error
      end
      expect(described_class.started?).to be false
    ensure
      release_heartbeat << true if release_heartbeat
      heartbeat_thread&.join(1)
    end
  end

  describe '.heartbeat' do
    it 'returns error when not started' do
      result = described_class.heartbeat
      expect(result[:error]).to eq(:not_started)
    end

    it 'binds the heartbeat before a scheduler is discovered and detaches that binding on shutdown' do
      described_class.boot
      allow(described_class.registry).to receive(:tick_host).and_return(nil)
      endpoint = Legion::Extensions::Tick::Helpers::Heartbeat
      callback = endpoint.operation
      expect(callback.call).to include(error: :no_tick_extension)
      described_class.shutdown
      expect(endpoint.operation).to be_nil
      expect(callback.call).to include(error: :stale_heartbeat)
    end

    it 'retains input when the scheduler is unavailable' do
      described_class.boot
      allow(described_class.registry).to receive(:tick_host).and_return(nil)
      frame = Legion::Gaia::InputFrame.new(content: 'do not lose this', channel_id: :cli)
      described_class.ingest(input_frame: frame)
      expect(described_class.heartbeat).to include(error: :no_tick_extension)
      expect(described_class.sensory_buffer.drain.map { |signal| signal[:value] }).to eq(['do not lose this'])
    end

    it 'does not start a new heartbeat after shutdown begins' do
      heartbeat_thread = nil
      release_heartbeat = nil
      shutdown_thread = nil
      described_class.boot
      registry = described_class.registry
      tick_host = instance_double('TickHost')
      heartbeat_entered = Queue.new
      release_heartbeat = Queue.new
      execute_count = 0
      execute_count_mutex = Mutex.new

      allow(registry).to receive(:tick_host).and_return(tick_host)
      allow(registry).to receive(:phase_handlers).and_return({})
      allow(tick_host).to receive(:execute_tick) do
        count = execute_count_mutex.synchronize do
          execute_count += 1
        end
        if count == 1
          heartbeat_entered << true
          release_heartbeat.pop
        end
        { results: {} }
      end
      allow(tick_host).to receive(:last_tick_result=)

      heartbeat_thread = Thread.new { described_class.heartbeat }
      Timeout.timeout(2) { heartbeat_entered.pop }
      shutdown_thread = Thread.new { described_class.shutdown }
      Timeout.timeout(2) { sleep 0.01 until described_class.shutting_down? }

      expect(described_class.heartbeat).to eq({ error: :not_started })

      release_heartbeat << true
      heartbeat_thread.join
      shutdown_thread.join
      expect(execute_count).to eq(1)
    ensure
      release_heartbeat << true if release_heartbeat
      heartbeat_thread&.join(1)
      shutdown_thread&.join(1)
    end

    it 'does not invoke phase handlers after shutdown starts' do
      heartbeat_thread = nil
      release_phase_call = nil
      shutdown_thread = nil
      described_class.boot
      registry = described_class.registry
      tick_host = instance_double('TickHost')
      heartbeat_entered = Queue.new
      release_phase_call = Queue.new
      phase_invoked = false

      phase_handler = lambda do |**|
        phase_invoked = true
        { invoked: true }
      end

      allow(registry).to receive(:tick_host).and_return(tick_host)
      allow(registry).to receive(:phase_handlers).and_return({ prediction_engine: phase_handler })
      allow(tick_host).to receive(:execute_tick) do |phase_handlers:, **|
        heartbeat_entered << true
        release_phase_call.pop
        phase_result = phase_handlers[:prediction_engine].call(
          state: {},
          signals: [],
          prior_results: {},
          context: {}
        )
        { results: { prediction_engine: phase_result } }
      end
      allow(tick_host).to receive(:last_tick_result=)

      heartbeat_thread = Thread.new { described_class.heartbeat }
      Timeout.timeout(2) { heartbeat_entered.pop }
      shutdown_thread = Thread.new { described_class.shutdown }
      Timeout.timeout(2) { sleep 0.01 until described_class.shutting_down? }

      release_phase_call << true
      heartbeat_thread.join
      shutdown_thread.join

      expect(phase_invoked).to be false
    ensure
      release_phase_call << true if release_phase_call
      heartbeat_thread&.join(1)
      shutdown_thread&.join(1)
    end

    it 'uses status-shaped skip results for quiescing phase handlers' do
      described_class.boot
      handlers = { prediction_engine: ->(**) { { invoked: true } } }
      wrapped = described_class.send(:quiescing_phase_handlers, handlers)

      described_class.instance_variable_set(:@shutting_down, true)

      expect(wrapped[:prediction_engine].call).to eq({ status: :skipped, reason: :gaia_shutting_down })
    end
  end

  describe 'background partner isolation' do
    it 'does not infer a human or private absence from anonymous ticks' do
      described_class.boot
      tick = instance_double('TickHost', execute_tick: { results: {} })
      allow(described_class.registry).to receive(:tick_host).and_return(tick)
      handlers = { prediction_engine: ->(**) { {} }, action_selection: ->(**) { {} } }
      allow(described_class.registry).to receive(:phase_handlers).and_return(handlers)
      6.times { described_class.heartbeat }
      expect(Legion::Gaia::BondRegistry.partner_entry).to be_nil
      expect(described_class.sensory_buffer.drain).to be_empty
      expect(described_class.last_valences).to eq([])
    end
  end

  describe '.status' do
    it 'returns started: false when not booted' do
      expect(described_class.status).to eq({ started: false })
    end

    it 'returns full status when booted' do
      described_class.boot
      status = described_class.status
      expect(status[:started]).to be true
      expect(status).to have_key(:extensions_loaded)
      expect(status).to have_key(:wired_phases)
      expect(status).to have_key(:buffer_depth)
      expect(status[:notification_gate]).to include(:schedule, :presence, :behavioral)
    end
  end

  describe '.boot with router mode' do
    it 'does not reuse an agent registration or write its trackers from a router after reload' do
      described_class.boot(agent_id: 'agent-before-reload')
      Legion::Gaia::BondRegistry.register(identity: 'old-owner', bond: :partner, strength: 0.9)
      expect(Legion::Gaia::TrackerPersistence.registered_trackers).not_to be_empty
      described_class.shutdown

      expect(Legion::Gaia::TrackerPersistence).not_to receive(:flush_all)
      described_class.boot(mode: :router)
      expect(Legion::Gaia::BondRegistry.all_bonds).to be_empty
      expect(Legion::Gaia::TrackerPersistence.registered_trackers).to be_empty
      expect(described_class.agent_id).to be_nil
      expect(described_class.mind).to be_nil
      expect(described_class.heartbeat).to eq(error: :router_only)
      expect(described_class.shutdown).to include(stopped: true)
    end

    it 'clears an unavailable prior lifecycle when switching from a failed agent to a router' do
      allow(described_class).to receive(:apollo_local_store).and_return(nil)
      described_class.boot
      expect(described_class.status[:persistence_ready]).to be(false)
      Legion::Gaia::BondRegistry.mark_lifecycle_unavailable!
      described_class.shutdown
      described_class.boot(mode: :router)
      expect(Legion::Gaia::BondRegistry.lifecycle_ready?).to be(true)
      expect(Legion::Gaia::BondRegistry.blocked?(identity: 'new-owner')).to be(false)
    end

    it 'boots in router mode' do
      described_class.boot(mode: :router)
      expect(described_class.router_mode?).to be true
      expect(described_class.router_bridge).to be_a(Legion::Gaia::Router::RouterBridge)
      expect(described_class.sensory_buffer).to be_nil
      expect(described_class.registry).to be_nil
    end

    it 'boots in agent mode by default' do
      described_class.boot
      expect(described_class.router_mode?).to be false
      expect(described_class.sensory_buffer).to be_a(Legion::Gaia::SensoryBuffer)
    end

    it 'includes mode in status' do
      described_class.boot(mode: :router)
      status = described_class.status
      expect(status[:mode]).to eq(:router)
      expect(status[:router_routes]).to eq(0)
    end
  end

  describe 'authenticated first contact and observation ownership' do
    include_context 'a local GAIA input store'

    before { described_class.boot }

    def human_frame(identity:, exchange_id:, **metadata)
      Legion::Gaia::InputFrame.new(content: 'hello', channel_id: :cli,
                                   session_continuity_id: metadata.delete(:session_continuity_id),
                                   auth_context: { principal_id: identity, user_id: "native-#{identity}" },
                                   metadata: { source_type: :human_direct, exchange_id: exchange_id }.merge(metadata))
    end

    it 'accepts the named Legion LLM input callback and deduplicates it across repeated calls' do
      frame = human_frame(identity: 'reader', exchange_id: 'turn-1')
      expect(described_class.ingest(input_frame: frame)).to include(ingested: true)
      expect(described_class.ingest(input_frame: frame)).to include(ingested: false, reason: :duplicate)
      expect(described_class.sensory_buffer.size).to eq(1)
    end

    it 'preserves first-contact channel details and never reinforces one input twice' do
      frame = human_frame(identity: 'A', exchange_id: 'a1')
      expect(described_class.ingest(input_frame: frame)[:ingested]).to be true
      entry = Legion::Gaia::BondRegistry.entry(identity: 'A')
      expect(entry).to include(last_channel: :cli, channel_identity: 'native-A')
      strength = entry[:strength]
      expect(described_class.ingest(input_frame: frame)).to include(ingested: false, reason: :duplicate)
      described_class.observe_from_pipeline(identity: 'A', exchange_id: 'a1',
                                            caller: { requested_by: { type: :human, principal_id: 'A' } })
      expect(Legion::Gaia::BondRegistry.entry(identity: 'A')[:strength]).to eq(strength)
      expect(described_class.partner_observations.map { |observation| observation[:identity] }).to eq(['A'])
    end

    it 'uses the request principal when the pipeline also supplies the display name' do
      caller = { requested_by: { type: :human, principal_id: 'system:reader', identity: 'reader' } }
      result = described_class.observe_from_pipeline(identity: 'reader', caller: caller, exchange_id: 'e1')
      expect(result).to include(observed: true, identity: 'system:reader')
      replay = described_class.observe_from_pipeline(identity: 'other', caller: caller, exchange_id: 'e1')
      expect(replay).to include(observed: false, reason: :duplicate)
    end

    it 'never learns a pipeline owner from a display name alone' do
      caller = { requested_by: { type: :human, identity: 'reader' } }
      result = described_class.observe_from_pipeline(identity: 'reader', caller: caller, exchange_id: 'e1')
      expect(result).to include(observed: false, reason: :unattributed_identity)
    end

    it 'observes an actual input even when its pipeline notification arrived first' do
      described_class.observe_from_pipeline(identity: 'A', exchange_id: 'a1',
                                            caller: { requested_by: { type: :human, principal_id: 'A' } })
      expect(described_class.ingest(input_frame: human_frame(identity: 'A', exchange_id: 'a1'))[:ingested]).to be true
      expect(described_class.partner_observations.map do |observation|
        observation[:observed_exchange_id]
      end).to eq(['a1'])
    end

    it 'does not give another principal the first human session' do
      first = described_class.ingest(input_frame: human_frame(identity: 'A', exchange_id: 'a1',
                                                              conversation_id: 'shared-label'))
      other = human_frame(identity: 'B', exchange_id: 'b1', conversation_id: 'shared-label',
                          session_continuity_id: first[:session_id])
      second = described_class.ingest(input_frame: other)
      expect(second[:session_id]).not_to eq(first[:session_id])
    end

    it 'does not borrow an unscoped response when feedback lacks correlation' do
      described_class.ingest(input_frame: human_frame(identity: 'A', exchange_id: 'feedback',
                                                      conversation_id: 'conversation'))
      observation = described_class.partner_observations.last
      expect(observation).to include(identity: 'A', conversation_id: 'conversation', observed_exchange_id: 'feedback')
      expect(observation.values_at(:exchange_id, :advisory_id, :in_reply_to)).to eq([nil, nil, nil])
      expect(Legion::Gaia::ResponseAttribution.status_for(identity: 'A')).to include(pending: 0, completed: 0)
    end

    it 'uses an explicit correction without requiring a scoped calibration provider' do
      Legion::Gaia::BondRegistry.register(identity: 'A', bond: :partner, strength: 0.8, origin: :observed)
      synapse = Legion::Gaia::BehavioralSynapse.crystallize(
        identity: 'A', domain: 'communication', directive: 'Use long paragraphs', origin: 'explicit'
      )
      caller = { requested_by: { type: :human, principal_id: 'A' } }
      advisory = Legion::Gaia::Advisory.advise(caller: caller, conversation_id: 'c1', exchange_id: 'response')
      described_class.record_response_applied(
        advisory_id: advisory.fetch(:advisory_id), identity: 'A',
        applied: { behavioral_synapse_ids: [synapse[:id]], delivery_status: :returned,
                   context_key: advisory.dig(:selected, :context_key), response_id: 'wire-reply',
                   conversation_id: 'c1', exchange_id: 'response' }
      )
      described_class.ingest(input_frame: human_frame(
        identity: 'A', exchange_id: 'correction', conversation_id: 'c1',
        advisory_id: advisory[:advisory_id], response_exchange_id: 'response',
        corrected_constraint: 'Use short bullets', domain: 'communication'
      ))
      following = Legion::Gaia::Advisory.advise(caller: caller, conversation_id: 'c1', exchange_id: 'next')
      expect(following.fetch(:partner_context_items)).to include(include(kind: 'trace', text: 'Use short bullets'))
      expect(following.fetch(:system_prompt)).not_to include('Use short bullets')
      expect(following.fetch(:system_prompt)).not_to include('Use long paragraphs')
      expect(Legion::Gaia::BehavioralSynapse.for(identity: 'A', domain: 'communication')[:confidence])
        .to be_within(0.0001).of(0.7)
    end
  end

  describe '.erase_attribution!' do
    it 'propagates implementation errors instead of reporting an ordinary storage failure' do
      allow(Legion::Gaia::ResponseAttribution).to receive(:erase_partner!).and_raise(FrozenError)
      expect { described_class.erase_attribution!(identity: 'A') }.to raise_error(FrozenError)
    end

    it 'reports the original parse failure to the framework' do
      failure = Legion::JSON::ParseError.build(IOError.new('invalid data'), 'bad input')
      allow(Legion::Gaia::ResponseAttribution).to receive(:erase_partner!).and_raise(failure)
      expect(described_class).to receive(:handle_exception) do |error, level:, operation:, **|
        expect(error).to equal(failure)
        expect(level).to eq(:warn)
        expect(operation).to eq('gaia.erase_attribution')
      end
      expect(described_class.erase_attribution!(identity: 'A')).to include(erased: false, reason: :erase_failed)
    end

    it 'does not acknowledge durable erasure without a storage receipt' do
      allow(described_class).to receive(:apollo_local_store).and_return(nil)
      expect(described_class.erase_attribution!(identity: 'A')).to include(erased: false, durable: false)
    end
  end
end
