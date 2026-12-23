# frozen_string_literal: true

require 'spec_helper'
require 'legion/gaia/channels/cli_adapter'
require 'legion/gaia/channels/slack_adapter'
require 'legion/gaia/channels/teams_adapter'
require 'legion/gaia/channels/teams/webhook_handler'
require 'legion/gaia/offline_handler'
require 'legion/gaia/router/worker_routing'

RSpec.describe Legion::Gaia, 'existing public callers' do
  let(:frame) { Legion::Gaia::OutputFrame.new(content: 'hello', channel_id: :cli) }
  let(:owner) { 'reader' }

  it 'uses the same registry and lifecycle barrier for positional and named identities' do
    bonds = Legion::Gaia::BondRegistry
    bonds.reset!
    bonds.register(owner, role: :partner, strength: 0.95)
    expect(bonds.role(owner)).to eq(:partner)
    expect(bonds.bond(owner)).to eq(bonds.bond(identity: owner))
    expect(bonds.partner?(owner)).to be(true)
    bonds.record_channel(owner, channel_id: :cli, channel_identity: 'reader-cli')
    expect(bonds.channel_identity(owner)).to eq('reader-cli')
    bonds.reinforce(owner, direct_address: true)
    expect(bonds.entry(identity: owner)[:reinforcement_count]).to eq(1)
    expect(bonds.set_bond_state(owner, :terminating)).to eq(:terminating)
    expect(bonds.terminating?(owner)).to be(true)
    expect(bonds.blocked?(identity: owner)).to be(true)
    expect { bonds.set_bond_state(owner, :active) }.to raise_error(ArgumentError)
    expect(bonds.record_bond_state!(identity: owner, state: :terminated)).to eq(:terminated)
    expect(bonds.bond_state(owner)).to eq(:terminated)
    expect(bonds.terminated?(owner)).to be(true)
    expect(bonds.bond(owner)).to eq(:unknown)
  ensure
    bonds.reset!
  end

  it 'retains named audit fields without confusing a separate event with request metadata' do
    ledger = Legion::Gaia::AuditObserver.instance
    ledger.reset!
    ledger.process_event(tools_used: [{ name: 'list' }], timestamp: Time.now.utc)
    ledger.process_event({ tools_used: [{ name: 'compare' }] })
    ledger.process_event(event: { tools_used: [{ name: 'explain' }] }, tools_used: [{ name: 'ignored' }])
    ledger.process_event(event: nil, tools_used: [{ name: 'ignored' }])
    caller = { requested_by: { type: :human, identity: 'display' } }
    expect(ledger.process_event(caller: caller, tools_used: [{ name: 'unscoped' }]))
      .to include(observed: false, reason: :unattributed_identity)
    expect(ledger.tool_patterns.keys).to contain_exactly('list', 'compare', 'explain')
  ensure
    ledger.reset!
  end

  it 'preserves the original channel factories, frame translation, rendering and output buffer' do
    cli = Legion::Gaia::Channels::CliAdapter.from_settings({ channels: { cli: { enabled: true } } })
    expect(cli.translate_inbound('Hello', principal_id: owner).content).to eq('Hello')
    rendered = Legion::Gaia::ChannelAwareRenderer.new.render(frame)
    expect(cli.deliver(cli.translate_outbound(rendered))).to eq('hello')
    expect(cli.drain_output).to eq(['hello'])
    slack = Legion::Gaia::Channels::SlackAdapter.new
    expect(slack.translate_inbound({ text: 'hi', user: 'one', channel: 'room' }).content).to eq('hi')
    expect(slack.translate_outbound(frame)).to include(text: 'hello')
    expect(Legion::Gaia::IntentClassifier.classify('Hello')).to eq(:greeting)
    expect(Legion::Gaia::IntentClassifier.direct_engage?('Gaia?')).to be(true)
  end

  it 'uses the same Teams tenant for positional stores and named lookups' do
    teams = Legion::Gaia::Channels::TeamsAdapter.new
    activity = { id: 'message', type: 'message', text: 'hi', serviceUrl: 'https://chat.example',
                 conversation: { id: 'room', tenantId: 'tenant', conversationType: 'personal' },
                 from: { id: 'person', aadObjectId: 'fixture' }, channelData: { tenant: { id: 'tenant' } } }
    auth = Legion::Gaia::Channels::Teams::BotFrameworkAuth
    expect(auth.extract_identity(activity)).to include(tenant_id: 'tenant', user_id: 'person')
    expect(auth.validate_token('invalid', app_id: 'test')[:valid]).to be(false)
    expect(teams.translate_inbound(activity).content).to eq('hi')
    store = teams.conversation_store
    store.store_from_activity(activity)
    expect(store.lookup('room', tenant_id: 'tenant')).to eq(store.conversation(conversation_id: 'room'))
    expect(store.lookup_user_profile('person', tenant_id: 'tenant')).to eq(store.user_profile(user_id: 'person'))
    expect(store.conversations_for_user('person', tenant_id: 'tenant').first.conversation_id).to eq('room')
    expect(store.lookup('room', tenant_id: 'other')).to be_nil
    expect(store.remove('room', tenant_id: 'tenant').conversation_id).to eq('room')
    expect(store.lookup('room')).to be_nil
  end

  it 'calls a positional Teams plugin once per verified request with its actual arguments' do
    provider = Object.new
    def provider.app_id = 'configured'
    def provider.validate_inbound(token) = { valid: token == 'accepted' }
    def provider.received = @received ||= []
    def provider.conversation_store = self
    def provider.store_from_activity(payload) = received << payload[:id]

    def provider.translate_inbound(payload)
      received << payload[:id]
      nil
    end

    receiver = Legion::Gaia::Channels::Teams::WebhookHandler.new(provider)
    message = { type: 'message', id: 'one' }
    expect(receiver.handle(request_body: message, auth_header: 'Bearer rejected')).to include(status: 401)
    expect(provider.received).to be_empty
    expect(receiver.handle(request_body: message, auth_header: 'Bearer accepted')).to include(status: 400)
    updated = { type: 'conversationUpdate', id: 'two' }
    expect(receiver.handle(request_body: updated, auth_header: 'Bearer accepted')).to include(status: 200)
    expect(provider.received).to eq(%w[one two])
  end

  it 'accepts both field and object forms in the existing signal and session stores' do
    buffer = Legion::Gaia::SensoryBuffer.new
    buffer.push(identity: owner, conversation_id: 'thread')
    buffer.push({ identity: owner, conversation_id: 'second' })
    buffer.push(signal: { identity: 'other' }, request_id: 'ignored')
    expect(buffer.erase_identity(identity: owner)).to eq(2)
    expect(buffer.drain.first.except(:received_at)).to eq(identity: 'other', salience: 0.0, source_type: :ambient)
    sessions = Legion::Gaia::SessionStore.new
    session = sessions.find_or_create(identity: owner)
    sessions.touch(session.id, channel_id: :cli)
    expect(sessions.get(session.id).channel_history).to include(:cli)
    expect(sessions.remove(session.id).identity).to eq(owner)
    expect(sessions.session(session_id: session.id)).to be_nil
  end

  it 'keeps the original delayed reply deadline across both API shapes' do
    gate = Legion::Gaia::NotificationGate.new
    expect(gate.enqueue(frame)).to eq(:delayed)
    item = gate.delay_queue.flush.fetch(0)
    gate.delay_queue.requeue(item)
    expect(gate.delay_queue.pending.first).to include(frame: frame, queued_at: item[:queued_at], retry_count: 1)
    gate.enqueue(frame.with(metadata: { identity: owner }))
    expect(gate.erase_identity(identity: owner)).to eq(1)
    expect(gate.delay_queue.erase_identity(identity: owner)).to eq(0)
    expect(gate.pending_count).to eq(1)
  end

  it 'retains existing callers for workers, offline presence, history, runner hosts and tracker registration' do
    routes = Legion::Gaia::Router::WorkerRouting.new
    routes.register(identity: owner, worker_id: 'worker-a')
    expect(routes.resolve(owner)).to include(worker_id: 'worker-a')
    expect(routes.resolve_worker_id(owner)).to eq('worker-a')
    routes.unregister(owner)
    expect(routes.resolve(identity: owner)).to be_nil
    offline = Legion::Gaia::OfflineHandler
    offline.record_presence('worker-a')
    expect(offline.agent_online?('worker-a')).to be(true)
    expect(offline.pending_count('worker-a')).to eq(0)
    expect(offline.drain_pending('worker-a')).to be_empty
    history = Legion::Gaia::TickHistory.new
    history.record({ results: { emotional_evaluation: { status: :completed } } })
    expect(history.recent.first).to include(phase: 'emotional_evaluation')
    extension = Module.new
    host = Legion::Gaia::RunnerHost.new(extension)
    expect(host.runner_module).to equal(extension)
    ledger = Legion::Gaia::TrackerPersistence
    ledger.register_tracker(:test_reader, tracker: host, tags: ['test'])
    expect(ledger.registered_trackers[:test_reader]).to include(tracker: host)
  ensure
    offline&.reset!
    ledger&.unregister_tracker(name: :test_reader)
  end

  describe 'adapter discovery' do
    include_context 'a verified GAIA partnership'

    it 'gives positional and keyword factories the same complete settings exactly once' do
      legacy = Class.new
      named = Class.new
      calls = []
      legacy.define_singleton_method(:from_settings) { |options| (calls << options) && nil }
      named.define_singleton_method(:from_settings) { |settings:| (calls << settings) && nil }
      allow(Legion::Gaia::ChannelAdapter).to receive(:adapter_classes).and_return([legacy, named])
      restart
      expect(calls).to eq([Legion::Settings[:gaia], Legion::Settings[:gaia]])
    end
  end
end
