# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Router::TeamsDelivery do
  include_context 'a verified GAIA partnership'

  let(:person) { 'teams:tenant:owner' }
  let(:worker) { 'worker-a' }
  let(:registry) { Legion::Gaia::ChannelRegistry.new }
  let(:adapter) { Legion::Gaia::Channels::TeamsAdapter.new(app_id: 'bot') }
  let(:router) do
    Legion::Gaia::Router::RouterBridge.new(channel_registry: registry, allowed_worker_ids: [worker])
  end
  let(:mesh) { Legion::Extensions::Mesh::Helpers::GaiaRouter }
  let(:ledger) { Legion::Gaia::ResponseAttribution }
  let(:examples) do
    Legion::JSON.load(File.read(File.expand_path('../../../../examples/conversations/rehearsal.json', __dir__)))
  end
  let(:turns) { examples.fetch(:turns) }
  let(:requests) { [] }
  let(:replies) { [] }
  let(:receipts) { [] }
  let(:sends) { [] }
  let(:wire) { { status: 201, result: { 'id' => 'teams-activity' } } }
  let(:publication_results) { [] }
  let(:refusals) { [] }
  let(:receipt_capable) { true }

  around do |example|
    Legion::Settings.with_overlay(gaia: { router: { worker_id: worker } }) { example.run }
  end

  before do
    allow(Legion::LLM).to receive(:started?).and_return(true)
    allow(Legion::LLM).to receive(:structured) do |messages:, **|
      input = Legion::JSON.load(messages.last.fetch(:content))
      { valid: true, data: interpretation(input) }
    end
    allow(Legion::LLM).to receive(:chat) do |messages:, **|
      input = Legion::JSON.load(messages.last.fetch(:content))
      narration(text: Legion::JSON.dump(interpretation(input)))
    end
    adapter.start
    registry.register(adapter: adapter)
    router.start
    router.worker_routing.register(identity: person, worker_id: worker)
    connect_recorders
  end

  after { router.stop }

  def interpretation(input)
    return examples.fetch(input[:stage].to_sym) if input[:stage]
    return { checks: input[:candidates].map { |item| { ref: item[:ref], supported: true } } } if input[:candidates]

    turns.values.find { |turn| turn[:human] == input[:human] }.fetch(:interpretation)
  end

  def worker_session
    mesh.session(role: :agent)
  end

  def router_session
    mesh.session(role: :router)
  end

  # Only transport and the Bot Framework call are recorded. The worker commits
  # a real turn, selects its own work, and reloads its actual SQLite journal.
  def connect_recorders
    connect_worker
    connect_router
  end

  def connect_worker
    allow(router_session).to receive(:publish_input) do |frame:, worker_id:, **|
      expect(worker_id).to eq(worker)
      requests << Legion::JSON.load(Legion::JSON.dump(frame))
      requests.last[:metadata].delete(:teams_delivery_v1) unless receipt_capable
      result = Legion::Gaia.agent_bridge.ingest_from_payload(payload: requests.last, session: worker_session)
      expect(result).to include(ingested: true, observed: true, status: :accepted,
                                learned: result.fetch(:evidence_changes).any?)
      { success: true }
    end
    allow(worker_session).to receive(:publish_output) do |frame:, **|
      next { success: false, reason: refusals.shift } if refusals.any?

      replies << Legion::JSON.load(Legion::JSON.dump(frame))
      { success: true }
    end
  end

  def connect_router
    allow(router_session).to receive(:publish_receipt) do |receipt:, worker_id:, **|
      expect(worker_id).to eq(worker)
      expect(mesh.valid_receipt?(payload: receipt)).to be(true)
      receipts << Legion::JSON.load(Legion::JSON.dump(receipt))
      { success: publication_results.shift != false }
    end
    allow(adapter).to receive(:deliver_via_bot) do |rendered, reference|
      sends << [reference.user_id, rendered[:text]]
      wire
    end
  end

  def activity(text:, id: 'question', reply_to: nil)
    activity = {
      type: 'message', id: id, text: text, replyToId: reply_to, serviceUrl: 'https://example.invalid',
      conversation: { id: 'room', tenantId: 'tenant', conversationType: 'personal' },
      from: { id: 'member', aadObjectId: 'owner' }, recipient: { id: 'bot' }
    }
    adapter.translate_inbound(raw_input: activity)
  end

  def inbound(text:, id: 'question', reply_to: nil)
    input = activity(text: text, id: id, reply_to: reply_to)
    expect(router.route_inbound(input_frame: input)).to include(routed: true)
    Legion::Gaia.heartbeat
    input
  end

  def prepare_reply
    %i[pattern echo].each do |step|
      submit(text: turns.fetch(step).fetch(:human), id: step.to_s, thread: step.to_s)
    end
    %i[planned drafted ready].each do |stage|
      expect(IndividualityDemo.idle_tick.dig(:initiative, :status)).to eq(stage)
    end
    input = inbound(text: turns.fetch(:checklist).fetch(:human))
    offer = advice(id: 'question', thread: 'room')
    item = offer.fetch(:partner_context_items).find { |row| row[:kind] == 'artifact' }
    { content: item.fetch(:text), channel_id: :teams, in_reply_to: input.id, advisory_id: offer[:advisory_id],
      applied: { adjustment_ids: [item.fetch(:id)] } }
  end

  def delivery(payload = replies.first)
    router.route_outbound(payload: payload, session: router_session)
  end

  def confirm(payload = receipts.first, session: worker_session)
    Legion::Gaia.agent_bridge.confirm_delivery(payload: payload, session: session)
  end

  def delivered(**changes)
    links = { conversation_id: 'room', context_key: 'global', in_reply_to: 'teams-activity',
              dialogue_scope: Legion::Gaia.dialogue_scope(identity: person) }
    ledger.delivered_goals(identity: person, **links.merge(changes))
  end

  def send_feedback
    text = 'La lista de cañas del oboe no me ayudó.'
    goal = { kind: 'goal', scope: 'standing', topic: '', value: '', action: 'unhelpful', ref: 'p2',
             source: 'explicit', confidence: 0.99, cues: [], evidence: text,
             evidence_requirement: { source_phrase: '', coverage: 'none', evidence: '', references: [] },
             review_requirement: { kind: 'none', claim: '', evidence: '' }, deliverable_requirement: [] }
    turns[:feedback] = { human: text, interpretation: {
      domain: 'general', topic: 'cañas del oboe', cues: ['oboe'], relevant_ids: ['p2'],
      signals: [], preferences: [], concepts: [goal], direction: { check: '', countercheck: '', evidence: '', ref: '' }
    } }
    inbound(text: text, id: 'feedback', reply_to: 'teams-activity')
  end

  it 'accepts the delayed channel ID after restart and credits the exact work once on a later human reply' do
    args = prepare_reply
    goal = report.fetch(:pursuits).first
    old = worker_session
    expect(Legion::Gaia.respond(**args)).to include(published: true)
    expect(delivered).to be_empty
    expect(delivery).to include(delivered: true, receipt_published: true)
    expect(delivery).to include(delivered: false)
    expect(sends).to eq([['member', args[:content]]])
    expect(receipts.size).to eq(1)
    expect(delivered).to be_empty
    stored = Legion::JSON.dump(ledger.to_apollo_entries)
    expect(stored).not_to include(requests.first[:route_token], args[:content].lines.first.strip, 'example.invalid')
    restart
    expect(confirm(session: old)).to include(confirmed: false)
    expect(delivered).to be_empty
    2.times { expect(confirm).to include(confirmed: true) }
    expect(delivered).to eq([goal[:id]])
    expect(delivered(conversation_id: 'other')).to be_empty
    expect(delivered(in_reply_to: 'question')).to be_empty
    expect(delivered(in_reply_to: args[:advisory_id])).to be_empty
    expect(ledger.status_for(identity: person)).to include(pending: 1)
    expect(report[:observations]).to eq(3)
    expect(report[:pursuits].first[:status]).to eq('ready')
    restart
    expect(delivered).to eq([goal[:id]])
    send_feedback
    expect(report[:pursuits].first).to include(status: 'abandoned', outcome: 'unhelpful')
    expect(report[:observations]).to eq(4)
    expect(sends.size).to eq(1)
  end

  it 'refuses unselected, omitted and cross-owner work without granting credit for publication' do
    args = prepare_reply
    [{ content: 'Different text' }, { applied: { adjustment_ids: ['other'] } }, { metadata: { identity: 'other' } },
     { metadata: { tenant_id: 'other' } }, { advisory_id: 'unknown' }].each do |changes|
      expect(Legion::Gaia.respond(**args, **changes)).to include(published: false)
    end
    expect(replies).to be_empty
    expect(Legion::Gaia.respond(**args)).to include(published: true)
    expect(replies.size).to eq(1)
    expect(delivery(replies.first.merge(content: 'A different answer'))).to include(delivered: false)
    expect(delivery).to include(delivered: true)
    [{ id: 'other' }, { in_reply_to: 'other' }, { worker_id: 'other' }, { binding: '0' * 64 },
     { expires_at: Time.now.to_i - 1 }].each do |changes|
      expect(confirm(receipts.first.merge(changes))).to include(confirmed: false)
    end
    expect(delivered).to be_empty
    expect(confirm).to include(confirmed: true)
    expect(confirm(receipts.first.merge(response_id: 'other'))).to include(confirmed: false)
  end

  it 'retries only the receipt after a confirmed send' do
    publication_results << false
    expect(Legion::Gaia.respond(**prepare_reply)).to include(published: true)
    expect(delivery).to include(delivered: true, receipt_published: false)
    expect(delivery).to include(delivered: true, receipt_published: true)
    expect(receipts.size).to eq(2)
    expect(receipts.first).to eq(receipts.last)
    expect(sends.size).to eq(1)
    expect(confirm).to include(confirmed: true)
  end

  it 'preserves the accepted personal reply when another input reaches the pending limit' do
    args = prepare_reply
    Legion::Settings.with_overlay(gaia: { tick: { signal_capacity: 1 } }) do
      other = activity(text: 'another question', id: 'other')
      expect(router.route_inbound(input_frame: other)).to include(routed: false, reason: :pending_full)
    end
    expect(Legion::Gaia.respond(**args)).to include(published: true)
    expect(delivery).to include(delivered: true)
    expect(sends.size).to eq(1)
  end

  it 'can reuse the offer after a definite refusal before transport admission' do
    args = prepare_reply
    refusals << :no_transport
    expect(Legion::Gaia.respond(**args)).to include(published: false, reason: :no_transport)
    expect(delivered).to be_empty
    expect(Legion::Gaia.respond(**args)).to include(published: true)
    expect(delivery).to include(delivered: true)
    expect(sends.size).to eq(1)
    expect(confirm).to include(confirmed: true)
  end

  it 'quarantines an interruption after calling the adapter' do
    expect(Legion::Gaia.respond(**prepare_reply)).to include(published: true)
    expect(adapter).to receive(:deliver_via_bot).once.and_raise(IOError, 'lost reply')
    expect { delivery }.to raise_error(IOError, 'lost reply')
    expect(delivery).to include(delivered: false)
    expect(receipts).to be_empty
  end

  it 'rejects a new personal recipient in the same tenant and room' do
    expect(Legion::Gaia.respond(**prepare_reply)).to include(published: true)
    adapter.conversation_store.store(tenant_id: 'tenant', conversation_id: 'room', conversation_type: 'personal',
                                     user_id: 'different', service_url: 'https://example.invalid')
    expect(delivery).to include(delivered: false)
    expect(sends).to be_empty
    expect(receipts).to be_empty
  end

  it 'refuses a replacement adapter even for the original channel' do
    expect(Legion::Gaia.respond(**prepare_reply)).to include(published: true)
    replacement = Legion::Gaia::Channels::TeamsAdapter.new(app_id: 'other')
    replacement.start
    registry.register(adapter: replacement)
    expect(replacement).not_to receive(:deliver)
    expect(delivery).to include(delivered: false)
    expect(sends).to be_empty
    expect(receipts).to be_empty
  end

  it 'refuses a pending send when the original reservation expires' do
    expect(Legion::Gaia.respond(**prepare_reply)).to include(published: true)
    deadline = requests.first.dig(:metadata, :teams_delivery_v1)
    allow(Time).to receive(:now).and_return(Time.at(deadline).utc)
    expect(delivery).to include(delivered: false)
    expect(sends).to be_empty
    expect(receipts).to be_empty
  end

  it 'does not apply a delayed receipt to forgotten work' do
    expect(Legion::Gaia.respond(**prepare_reply)).to include(published: true)
    expect(delivery).to include(delivered: true)
    forgotten = Legion::Gaia.record_goal_feedback(identity: person, goal_id: report[:pursuits].first[:id],
                                                  outcome: 'forgotten', evidence_id: 'remove', confirm: true)
    expect(forgotten).to include(recorded: true)
    restart
    expect(confirm).to include(confirmed: false)
    expect(delivered).to be_empty
    expect(report[:pursuits]).to be_empty
  end

  it 'keeps ordinary replies uncredited when a worker does not request a receipt' do
    args = prepare_reply.except(:applied, :advisory_id)
    expect(Legion::Gaia.respond(**args)).to include(published: true)
    expect(replies.first[:metadata]).to eq(identity: person)
    expect(delivery).to include(delivered: true)
    expect(receipts).to be_empty
    expect(delivered).to be_empty
  end

  context 'when the router has no receipt support' do
    let(:receipt_capable) { false }

    it 'refuses explicit tracking without consuming the route for an ordinary reply' do
      args = prepare_reply
      expect(Legion::Gaia.respond(**args)).to include(published: false, reason: :invalid_delivery)
      expect(replies).to be_empty
      expect(Legion::Gaia.respond(**args.except(:applied, :advisory_id))).to include(published: true)
      expect(delivery).to include(delivered: true)
      expect(sends.size).to eq(1)
      expect(receipts).to be_empty
      expect(delivered).to be_empty
    end
  end

  it 'never diverts a tracked reply to a local adapter when the worker bridge is absent' do
    args = prepare_reply
    Legion::Settings.with_overlay(gaia: { router: { worker_id: nil } }) do
      restart
      expect(Legion::Gaia.agent_bridge).to be_nil
      Legion::Gaia.channel_registry.register(adapter: adapter)
      frame = activity(text: turns.fetch(:leaving).fetch(:human), id: 'local')
      expect(Legion::Gaia.ingest(input_frame: frame)).to include(ingested: true)
      expect(Legion::Gaia.output_router).not_to receive(:route)
      expect(Legion::Gaia.respond(**args, in_reply_to: frame.id))
        .to include(delivered: false, published: false, reason: :invalid_delivery)
      expect(sends).to be_empty
    end
  end

  [{}, { id: 'activity', 'id' => 'other' }, { id: 'activity', 'id' => nil },
   { id: 'activity', 'id' => false }].each do |body|
    it "declines a 201 without one unambiguous activity ID in #{body.inspect}" do
      wire.replace(status: 201, result: body)
      expect(Legion::Gaia.respond(**prepare_reply)).to include(published: true)
      expect(delivery).to include(delivered: false, reason: :unconfirmed_delivery)
      expect(sends.size).to eq(1)
      expect(receipts).to be_empty
    end
  end

  it 'does not grant an ambiguous success or resend it' do
    wire.replace(status: 202, result: {})
    expect(Legion::Gaia.respond(**prepare_reply)).to include(published: true)
    2.times { expect(delivery).to include(delivered: false) }
    expect(sends.size).to eq(1)
    expect(receipts).to be_empty
  end
end
