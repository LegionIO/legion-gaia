# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Prepared work and explicitly requested replies' do
  include_context 'a verified GAIA partnership'

  let(:gate) { Legion::Gaia.output_router.notification_gate }
  let(:adapter) do
    Class.new do
      attr_reader :deliveries, :rendered
      attr_accessor :failed_room

      def initialize
        @deliveries = []
        @rendered = []
      end

      def channel_id = :teams
      def started? = true
      def stop = nil
      def last_presence_status = nil

      def translate_outbound(output_frame:, **)
        @rendered << output_frame
        output_frame.content
      end

      def deliver(rendered_content:, conversation_id:, tenant_id:, **)
        raise IOError, 'unconfirmed delivery' if conversation_id == failed_room

        @deliveries << [tenant_id, conversation_id, rendered_content]
        { delivered: true, message_id: "receipt-#{@deliveries.size}" }
      end
    end.new
  end

  before { Legion::Gaia.channel_registry.register(adapter: adapter) }

  def contact(id:, owner: person, room: 'original', project: nil, exchange: id, **)
    frame = Legion::Gaia::InputFrame.new(
      id: id, content: 'What should we check?', channel_id: :teams, principal_id: owner,
      metadata: { source_type: :human_direct, tenant_id: 'workspace', conversation_id: room,
                  exchange_id: exchange, project: project }.compact
    )
    expect(Legion::Gaia.ingest(input_frame: frame)).to include(ingested: true, observed: true, learned: false)
  end

  def reply(id:, text: 'reply', **)
    Legion::Gaia.respond(content: text, channel_id: :teams, in_reply_to: id)
  end

  let(:dispatcher) { Legion::Gaia.proactive_dispatcher }

  def directed(id:, owner: person, room: 'original', **)
    { identity: owner, conversation_id: room, tenant_id: 'workspace', channel_id: :teams,
      in_reply_to: id, content: 'requested reply', trigger: { reason: :insight, priority: :normal } }
  end

  describe '#process_dream_proactive' do
    it 'withholds an ungranted partner reflection suggestion without selecting a partner' do
      proposal = { type: :proactive_outreach, trigger: { reason: :insight, content: 'test' } }
      result = Legion::Gaia.send(:process_dream_proactive, { partner_reflection: { proactive_suggestion: proposal } })
      expect(result).to include(dispatched: false, reason: :no_outreach_grant)
      expect(dispatcher.pending_buffer).to be_empty
    end

    it 'does not let an action selection invent permission from a known input' do
      contact(id: 'action')
      proposal = directed(id: 'action')
      result = Legion::Gaia.send(:process_dream_proactive, { action_selection: { proactive_outreach: proposal } })
      expect(result).to include(dispatched: false, reason: :no_outreach_grant)
      Legion::Gaia.heartbeat
      expect(dispatcher.pending_buffer).to be_empty
      expect(adapter.deliveries).to be_empty
    end

    it 'does nothing with nil dream results' do
      expect(Legion::Gaia.send(:process_dream_proactive, nil)).to be_nil
      expect(dispatcher.pending_buffer).to be_empty
    end

    it 'does nothing without proactive intent' do
      results = { partner_reflection: { bonds_reflected: 1 } }
      expect(Legion::Gaia.send(:process_dream_proactive, results)).to be_nil
      expect(dispatcher.pending_buffer).to be_empty
    end
  end

  describe '#try_dispatch_pending' do
    it 'dispatches one explicitly requested reply after three delayed heartbeats' do
      contact(id: 'one')
      intent = directed(id: 'one')
      gate.update_presence(availability: 'DoNotDisturb', identity: person)
      expect(dispatcher.queue_intent(intent: intent)).to include(queued: true)
      3.times do
        Legion::Gaia.heartbeat
        expect(dispatcher.pending_buffer).to eq([intent])
        expect(gate.pending_count).to eq(0)
        expect(dispatcher.dispatches_today).to eq(0)
      end
      Legion::Gaia::BondRegistry.register(identity: 'other', role: :partner, priority: :primary,
                                          preferred_channel: :teams, channel_identity: 'different', strength: 1.0)
      gate.update_presence(availability: 'Available', identity: person)
      2.times { Legion::Gaia.heartbeat }
      expect(dispatcher.pending_buffer).to be_empty
      expect(adapter.deliveries).to eq([['workspace', 'original', 'requested reply']])
      expect(dispatcher.dispatches_today).to eq(1)
    end

    it 'composes only inside the operator call and uses normal priority for an ordinary reply' do
      contact(id: 'compose')
      gate.update_presence(identity: person, availability: 'Busy')
      expect(dispatcher).to receive(:llm_connected?).once.and_return(true)
      allow(dispatcher).to receive(:llm_chat) do
        # Run the real heartbeat while composition is still in progress.
        # Neither this call nor later blocked ticks may compose again.
        expect(dispatcher.pending_buffer).to be_empty
        expect(Legion::Gaia.heartbeat).not_to have_key(:error)
        expect(adapter.deliveries).to be_empty
        narration(text: 'completed reply')
      end
      request = directed(id: 'compose').except(:content).merge(trigger: { reason: :insight, content: 'summary' })
      expect(dispatcher.queue_intent(intent: request)).to include(queued: true)
      expect(dispatcher).to have_received(:llm_chat).once
      3.times { Legion::Gaia.heartbeat }
      expect(dispatcher.pending_buffer.size).to eq(1)
      expect(gate.pending_count).to eq(0)
      gate.update_presence(identity: person, availability: 'Available')
      Legion::Gaia.heartbeat
      expect(adapter.deliveries).to eq([['workspace', 'original', 'completed reply']])
      expect(dispatcher).to have_received(:llm_chat).once
      expect(dispatcher.dispatches_today).to eq(1)
    end

    it 'retains unbound manual proposals without generating or dispatching them on heartbeat' do
      expect(dispatcher).not_to receive(:llm_chat)
      intent = { type: :proactive_outreach, trigger: { reason: :insight, content: 'sample' } }
      dispatcher.queue_intent(intent: intent)
      Legion::Gaia.heartbeat
      expect(dispatcher.drain_pending).to eq([intent])
      expect(adapter.deliveries).to be_empty
    end

    it 'discards a queued operator reply during a live pause before the gate reopens' do
      contact(id: 'pause')
      expect(dispatcher.queue_intent(intent: directed(id: 'pause'))).to include(queued: true)
      Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
        dispatcher.process_pending
      end
      expect(dispatcher.pending_buffer).to be_empty
      Legion::Gaia.heartbeat
      expect(adapter.deliveries).to be_empty
      expect(dispatcher.dispatches_today).to eq(0)
    end

    it 'never revives a retained operator request or its binding after a restart' do
      contact(id: 'retired')
      previous = dispatcher
      original = directed(id: 'retired')
      expect(previous.queue_intent(intent: original)).to include(queued: true)
      restart
      Legion::Gaia.channel_registry.register(adapter: adapter)
      expect(previous.pending_buffer).to be_empty
      expect(previous.process_pending).to be_empty
      current = Legion::Gaia.proactive_dispatcher
      expect(current.dispatch_with_gate(intent: original)).to include(dispatched: false, reason: :stale_reply)
      Legion::Gaia.heartbeat
      expect(adapter.deliveries).to be_empty
      expect(current.dispatches_today).to eq(0)
    end

    it 'keeps a rate-limited request without blocking other owners' do
      contact(id: 'first')
      contact(id: 'other', owner: 'second', room: 'other')
      dispatcher.record_dispatch!(identity: person, channel_id: :teams, delivery_id: 'previous')
      dispatcher.queue_intent(intent: directed(id: 'first'))
      dispatcher.queue_intent(intent: directed(id: 'other', owner: 'second', room: 'other'))
      Legion::Gaia.heartbeat
      expect(dispatcher.pending_buffer).to eq([directed(id: 'first')])
      expect(adapter.deliveries).to eq([['workspace', 'other', 'requested reply']])
    end

    it 'keeps later work after one adapter failure and never retries an uncertain send' do
      %w[first second third].each do |id|
        contact(id: id, owner: id, room: id)
        dispatcher.queue_intent(intent: directed(id: id, owner: id, room: id))
      end
      adapter.failed_room = 'second'
      Legion::Gaia.heartbeat
      expect(dispatcher.pending_buffer).to be_empty
      expect(adapter.deliveries.map { |row| row[1] }).to eq(%w[first third])
      expect(dispatcher.dispatches_today).to eq(2)
      adapter.failed_room = nil
      Legion::Gaia.heartbeat
      expect(adapter.rendered.size).to eq(3)
    end
  end

  it 'retains completed Executive work for the next relevant request without initiating a message' do
    2.times do |index|
      submit(text: 'We keep breaking rollback on releases.', project: 'blue', id: "source-#{index}")
    end
    IndividualityDemo.idle_tick
    item = report(project: 'blue').fetch(:preparations).fetch(0)
    expect(item).to include(focus: 'rollback', status: 'prepared', revision: be_an(Integer))
    expect(Legion::Gaia.status[:proactive]).to include(outbound: :reply_only, automatic: false, pending: 0)
    submit(text: 'Can we ship?', project: 'blue', id: 'question')
    expect(directives(id: 'question').join).to include(item.fetch(:question))
    expect(directives(id: 'question', thread: 'unrelated').join).not_to include(item.fetch(:question))
    expect(adapter.deliveries).to be_empty
    expect(gate.pending_count).to eq(0)
  end

  it 'preserves the exact input binding during three delays and consumes it once' do
    contact(id: 'one')
    gate.update_presence(identity: person, channel_id: :teams, availability: 'DoNotDisturb')
    expect(reply(id: 'one')).to include(delivered: false, reason: :delayed, pending: 1)
    3.times do
      Legion::Gaia.heartbeat
      expect(gate.pending_count).to eq(1)
      expect(reply(id: 'one')).to include(delivered: false, reason: :duplicate)
    end
    expect(adapter.rendered).to be_empty
    Legion::Gaia::BondRegistry.register(identity: 'other', role: :partner, priority: :primary,
                                        preferred_channel: :teams, channel_identity: 'another', strength: 1.0)
    gate.update_presence(identity: person, channel_id: :teams, availability: 'Available')
    2.times { Legion::Gaia.heartbeat }
    expect(adapter.deliveries).to eq([%w[workspace original reply]])
    expect(adapter.rendered.first.metadata).to include(identity: person, conversation_id: 'original')
    expect(adapter.rendered.first.in_reply_to).to eq('one')
    expect(gate.pending_count).to eq(0)
    expect(reply(id: 'one')).to include(delivered: false, reason: :duplicate)
    expect(Legion::Gaia.proactive_dispatcher.dispatches_today).to eq(0)
  end

  it 'keeps one owner busy without delaying another and consumes a pause before reopening' do
    contact(id: 'busy')
    contact(id: 'ready', owner: 'reader-2', room: 'second')
    gate.update_presence(identity: person, channel_id: :teams, availability: 'Busy')
    expect(reply(id: 'busy')).to include(reason: :delayed)
    expect(reply(id: 'ready', text: 'other')).to include(delivered: true, message_id: 'receipt-1')
    Legion::Settings.with_overlay(gaia: { learning: { enabled: false } }) do
      Legion::Gaia.output_router.process_delayed
    end
    gate.update_presence(identity: person, channel_id: :teams, availability: 'Available')
    expect(Legion::Gaia.output_router.process_delayed).to be_empty
    expect(reply(id: 'busy')).to include(delivered: false)
    expect(adapter.deliveries).to eq([%w[workspace second other]])
  end

  it 'drops a delayed reply after the same person reuses a channel ID and conversation in a different project' do
    contact(id: 'reused', project: 'north', exchange: 'north-1')
    gate.update_presence(identity: person, availability: 'Busy')
    expect(reply(id: 'reused')).to include(reason: :delayed)
    contact(id: 'reused', project: 'south', exchange: 'south-1')
    gate.update_presence(identity: person, availability: 'Available')
    expect(Legion::Gaia.output_router.process_delayed).to contain_exactly(a_hash_including(reason: :stale_reply))
    expect(gate.pending_count).to eq(0)
    expect(adapter.rendered).to be_empty
    expect(adapter.deliveries).to be_empty
  end

  it 'discards a superseded binding while still busy and leaves a different conversation intact' do
    contact(id: 'reused', room: 'superseded')
    contact(id: 'second', owner: 'reader-2', room: 'remaining')
    gate.update_presence(availability: 'Busy')
    expect(reply(id: 'reused')).to include(reason: :delayed)
    expect(reply(id: 'second')).to include(reason: :delayed)
    contact(id: 'reused', owner: 'reader-3', room: 'different')
    expect(Legion::Gaia.output_router.process_delayed).to contain_exactly(a_hash_including(reason: :stale_reply))
    expect(gate.pending_count).to eq(1)
    expect(adapter.rendered).to be_empty
    gate.update_presence(availability: 'Available')
    Legion::Gaia.output_router.process_delayed
    expect(adapter.deliveries).to eq([%w[workspace remaining reply]])
  end

  it 'does not retry an uncertain delivery or consume another thread when an adapter raises' do
    gate.update_presence(availability: 'DoNotDisturb')
    contact(id: 'one', room: 'broken')
    contact(id: 'two', owner: 'reader-2', room: 'other')
    expect(reply(id: 'one')).to include(reason: :delayed)
    expect(reply(id: 'two')).to include(reason: :delayed)
    adapter.failed_room = 'broken'
    gate.update_presence(availability: 'Available')
    outcomes = Legion::Gaia.output_router.process_delayed
    expect(outcomes).to match([
                                a_hash_including(delivered: false, reason: :unconfirmed_delivery),
                                a_hash_including(delivered: true, message_id: 'receipt-1')
                              ])
    expect(adapter.deliveries).to eq([%w[workspace other reply]])
    expect(gate.pending_count).to eq(0)
    expect(Legion::Gaia.output_router.process_delayed).to be_empty
    expect(reply(id: 'one')).to include(delivered: false, reason: :duplicate)
    expect(adapter.rendered.size).to eq(2)
  end

  it 'does not let a reply select another channel or acquire a proactive destination' do
    contact(id: 'one')
    result = Legion::Gaia.respond(content: 'blocked', channel_id: :teams, in_reply_to: 'one',
                                  metadata: { proactive: true, target_user: 'another' })
    expect(result).to include(delivered: false)
    expect(adapter.rendered).to be_empty
    expect(gate.pending_count).to eq(0)
  end

  it 'drops delayed work on shutdown and refuses both the retired router and a stale reply after reboot' do
    contact(id: 'before')
    previous = Legion::Gaia.output_router
    gate.update_presence(identity: person, channel_id: :teams, availability: 'Busy')
    expect(reply(id: 'before')).to include(reason: :delayed)
    restart
    Legion::Gaia.channel_registry.register(adapter: adapter)
    expect(previous.process_delayed).to be_empty
    expect(gate.pending_count).to eq(0)
    expect(reply(id: 'before')).to include(delivered: false)
    expect(adapter.deliveries).to be_empty
  end
end
