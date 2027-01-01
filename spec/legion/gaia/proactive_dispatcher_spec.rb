# frozen_string_literal: true

require 'spec_helper'
require 'legion/gaia/proactive_dispatcher'

RSpec.describe Legion::Gaia::ProactiveDispatcher do
  subject(:dispatcher) { described_class.new }

  describe 'limits' do
    it 'preserves zero dispatch and pending limits from the registered settings' do
      Legion::Settings.with_overlay(gaia: { proactive: { max_per_day: 0, max_pending: 0 } }) do
        dispatcher.queue_intent(intent: { id: 'one' })
        expect(dispatcher.pending_buffer).to be_empty
        expect(dispatcher.can_dispatch?).to be(false)
      end
    end

    it 'has default max_per_day of 3' do
      expect(dispatcher.max_per_day).to eq(3)
    end

    it 'has default min_interval of 7200 seconds' do
      expect(dispatcher.min_interval).to eq(7200)
    end

    it 'has default ignore_cooldown of 86400 seconds' do
      expect(dispatcher.ignore_cooldown).to eq(86_400)
    end
  end

  describe '#can_dispatch?' do
    it 'allows first dispatch' do
      expect(dispatcher.can_dispatch?).to be true
    end

    it 'blocks after max_per_day reached' do
      3.times { dispatcher.record_dispatch! }
      expect(dispatcher.can_dispatch?).to be false
    end

    it 'blocks within min_interval' do
      dispatcher.record_dispatch!
      expect(dispatcher.can_dispatch?).to be false
    end

    it 'allows after min_interval passes' do
      dispatcher.record_dispatch!
      dispatcher.instance_variable_get(:@dispatch_log).first[:at] = Time.now.utc - 7201
      expect(dispatcher.can_dispatch?).to be true
    end

    it 'blocks during ignore cooldown' do
      dispatcher.record_ignored!
      expect(dispatcher.can_dispatch?).to be false
    end

    it 'allows after ignore cooldown passes' do
      dispatcher.record_ignored!
      dispatcher.instance_variable_set(:@last_ignored_at, Time.now.utc - 86_401)
      expect(dispatcher.can_dispatch?).to be true
    end
  end

  describe '#record_dispatch!' do
    it 'increments dispatch count' do
      dispatcher.record_dispatch!
      expect(dispatcher.dispatches_today).to eq(1)
    end

    it 'prunes entries older than 24 hours' do
      dispatcher.instance_variable_set(:@dispatch_log,
                                       [{ at: Time.now.utc - 90_000 }, { at: Time.now.utc - 100 }])
      dispatcher.record_dispatch!
      expect(dispatcher.dispatches_today).to eq(2)
    end
  end

  describe '#record_ignored!' do
    it 'sets cooldown timestamp' do
      dispatcher.record_ignored!
      expect(dispatcher.instance_variable_get(:@last_ignored_at)).to be_a(Time)
    end
  end

  describe '#pending_buffer' do
    it 'starts empty' do
      expect(dispatcher.pending_buffer).to be_empty
    end

    it 'caps at 5 entries' do
      6.times { |i| dispatcher.queue_intent(intent: { id: i }) }
      expect(dispatcher.pending_buffer.size).to eq(5)
    end
  end

  describe 'verified reply dispatch' do
    let(:gate) { Legion::Gaia::NotificationGate.new }
    let(:registry) { Legion::Gaia::ChannelRegistry.new }
    let(:destination) { { identity: 'owner', channel_id: :teams, conversation_id: 'room', tenant_id: 'tenant' } }
    let(:intent) do
      destination.merge(type: :proactive_outreach, in_reply_to: 'input',
                        trigger: { reason: :insight, content: 'sample', priority: :normal })
    end
    let(:adapter) { instance_double(Legion::Gaia::Channels::TeamsAdapter, channel_id: :teams, started?: true) }
    let(:router) do
      Legion::Gaia::OutputRouter.new(channel_registry: registry, notification_gate: gate) do |output_frame:|
        output_frame.in_reply_to == 'input' && output_frame.channel_id == :teams &&
          output_frame.metadata.slice(:identity, :conversation_id, :tenant_id) == destination.except(:channel_id)
      end
    end
    let(:response) do
      Legion::LLM::Inference::Response.build(
        request_id: 'request', conversation_id: 'room', message: { role: :assistant, content: 'Hello!' },
        stop: { reason: :end_turn }
      )
    end

    before do
      Legion::Gaia::BondRegistry.reset!
      registry.register(adapter: adapter)
      allow(Legion::Gaia).to receive(:output_router).and_return(router)
      allow(adapter).to receive(:translate_outbound) { |output_frame:| output_frame.content }
      allow(adapter).to receive(:deliver).and_return(delivered: true, message_id: 'native-1')
      allow(Legion::LLM).to receive(:started?).and_return(true)
      allow(Legion::LLM).to receive(:chat).and_return(response)
    end

    after { Legion::Gaia::BondRegistry.reset! }

    it 'marks exactly one chat attempt with the actual prompt bytes and reply correlation before calling' do
      request = intent.merge(exchange_id: 'turn-1', trigger: { reason: :insight, content: 'Café 雪' })
      marker = nil
      expect(dispatcher.log).to receive(:unknown).once.ordered do |message, **fields|
        marker = message
        expect(fields).to include(conv_id: 'room', exchange_id: 'turn-1', channel: :teams, reason: :insight)
      end
      expect(Legion::LLM).to receive(:chat).once.ordered do |messages:, **|
        message = messages.last.fetch(:content)
        expect(message.bytesize).to be > message.length
        expect(marker).to start_with('action=gaia_llm_call source=legion-gaia operation=proactive_reply ' \
                                     "api=chat input_bytes=#{message.bytesize} ")
        expect(marker).to include('channel=teams', 'reason=insight', 'conversation_id=room')
        expect(marker).not_to include(request[:trigger][:content])
        response
      end
      expect(dispatcher.dispatch_with_gate(intent: request)).to include(dispatched: true, content: 'Hello!')
    end

    it 'marks the attempted call even when the reply is incomplete and omits an absent exchange' do
      expect(dispatcher.log).to receive(:unknown).once do |message, **fields|
        expect(message).to include('action=gaia_llm_call', 'conversation_id=room')
        expect(message).not_to include('exchange_id=')
        expect(fields).not_to have_key(:exchange_id)
      end
      allow(Legion::LLM).to receive(:chat).and_return(response.with(stop: { reason: :max_tokens }))
      expect(dispatcher.dispatch_with_gate(intent: intent)).to include(dispatched: false, reason: :no_content)
      expect(adapter).not_to have_received(:deliver)
    end

    it 'does not mark a request without a trigger reason' do
      expect(dispatcher.log).not_to receive(:unknown)
      expect(dispatcher.dispatch_with_gate(intent: intent.merge(trigger: {}))).to include(reason: :no_content)
      expect(Legion::LLM).not_to have_received(:chat)
    end

    it 'does not mark a reply withheld by the notification gate' do
      allow(gate).to receive(:evaluate).and_return(:withheld)
      expect(dispatcher.log).not_to receive(:unknown)
      expect(dispatcher.dispatch_with_gate(intent: intent)).to include(reason: :withheld)
      expect(Legion::LLM).not_to have_received(:chat)
    end

    it 'marks queued composition once and does not mark the later delivery' do
      expect(dispatcher.log).to receive(:unknown).once
      expect(dispatcher.queue_intent(intent: intent)).to include(queued: true)
      expect(dispatcher.process_pending).to contain_exactly(include(delivered: true, content: 'Hello!'))
      expect(Legion::LLM).to have_received(:chat).once
    end

    it 'delivers when allowed and charges exactly one confirmed reply' do
      result = dispatcher.dispatch_with_gate(intent: intent)
      expect(result).to include(dispatched: true, channel_id: :teams, delivery_id: 'native-1')
      expect(adapter).to have_received(:deliver).once.with(
        rendered_content: 'Hello!', conversation_id: 'room', tenant_id: 'tenant'
      )
      expect(Legion::LLM).to have_received(:chat).once.with(
        hash_including(debate: false, messages: [include(content: include('sample'))])
      )
      expect(dispatcher.dispatches_today).to eq(1)
    end

    it 'charges a native Teams activity once without retaining the response body' do
      receipt = { status: 201, result: { 'id' => 'native-2', 'text' => 'private' } }
      allow(adapter).to receive(:deliver).and_return(receipt)
      result = dispatcher.dispatch_with_gate(intent: intent.merge(content: 'reply'))
      expect(result).to include(dispatched: true, delivery_id: 'native-2')
      expect(result[:result]).to eq(delivered: true, status: 201, channel_id: :teams, response_id: 'native-2')
      expect(dispatcher.record_dispatch!(identity: 'owner', channel_id: :teams, delivery_id: 'native-2')).to be(false)
      expect(dispatcher.dispatches_today(identity: 'owner', channel_id: :teams)).to eq(1)
    end

    [{ status: 200, result: {} }, { status: 201, result: { id: 'one', 'id' => 'two' } },
     { status: 201, result: { id: 'one' }, message_id: 'other' },
     { status: 500, result: { id: 'one' } }].each do |receipt|
      it "does not charge an unconfirmed Teams receipt: #{receipt}" do
        allow(adapter).to receive(:deliver).and_return(receipt)
        expect(dispatcher.dispatch_with_gate(intent: intent.merge(content: 'reply'))).to include(dispatched: false)
        expect(dispatcher.dispatches_today).to eq(0)
      end
    end

    it 'keeps completed message text unchanged and skips generation' do
      expect(dispatcher.log).not_to receive(:unknown)
      text = "  The requested check finished.\n"
      expect(dispatcher.dispatch_with_gate(intent: intent.merge(content: text))).to include(content: text)
      expect(adapter).to have_received(:deliver).with(hash_including(rendered_content: text))
      expect(Legion::LLM).not_to have_received(:chat)
    end

    it 'blocks before generation when the personal limit is reached' do
      expect(dispatcher.log).not_to receive(:unknown)
      3.times do |index|
        dispatcher.record_dispatch!(identity: 'owner', channel_id: :teams, delivery_id: "receipt-#{index}")
      end
      expect(dispatcher.dispatch_with_gate(intent: intent)).to include(dispatched: false, reason: :rate_limited)
      expect(dispatcher.can_dispatch?(identity: 'other', channel_id: :teams)).to be(true)
      expect(Legion::LLM).not_to have_received(:chat)
    end

    it 'does not consume quota when downstream delivery fails' do
      allow(adapter).to receive(:deliver).and_return(delivered: false, error: :adapter_failed,
                                                     reason: :adapter_failed)
      expect(dispatcher.dispatch_with_gate(intent: intent)).to include(dispatched: false, reason: :adapter_failed)
      expect(dispatcher.dispatches_today).to eq(0)
    end

    it 'does not count an adapter acknowledgment without a native reference' do
      allow(adapter).to receive(:deliver).and_return(delivered: true)
      expect(dispatcher.dispatch_with_gate(intent: intent)).to include(dispatched: false, reason: :unconfirmed_delivery)
      expect(dispatcher.dispatches_today).to eq(0)
    end

    it 'does not broadcast when there is no partner channel' do
      expect(dispatcher.dispatch_with_gate(intent: intent.except(:channel_id))).to include(reason: :no_bound_reply)
      expect(Legion::LLM).not_to have_received(:chat)
      expect(adapter).not_to have_received(:deliver)
    end

    it 'never sends the local prompt when the model runtime is stopped' do
      expect(dispatcher.log).not_to receive(:unknown)
      allow(Legion::LLM).to receive(:started?).and_return(false)
      expect(dispatcher.dispatch_with_gate(intent: intent)).to include(reason: :no_content)
      expect(Legion::LLM).not_to have_received(:chat)
      expect(adapter).not_to have_received(:deliver)
    end

    it 'propagates programming failures across both generation and dispatch' do
      allow(Legion::LLM).to receive(:started?).and_return(true)
      failures = [
        FrozenError.new('immutable state'), Legion::LLM::Errors::InvalidRoutingContext.new,
        Legion::LLM::Errors::CapabilityUnsupported.new(provider: :fixture, capability: :chat)
      ]
      failures.each do |failure|
        allow(Legion::LLM).to receive(:chat).and_raise(failure)
        expect { dispatcher.dispatch_with_gate(intent: intent) }.to raise_error(failure)
      end
    end

    it 'reports a timeout with its original cause without sending the local prompt' do
      allow(Legion::LLM).to receive(:started?).and_return(true)
      allow(Legion::LLM).to receive(:chat) do
        raise Timeout::Error, 'private input', cause: IOError.new('private cause')
      end
      expect(dispatcher).to receive(:handle_exception) do |error, level:, operation:, **|
        expect(error).to be_a(Timeout::Error)
        expect(error.cause).to be_a(IOError)
        expect(error.message).to eq('private input')
        expect(level).to eq(:warn)
        expect(operation).to eq('gaia.proactive_dispatcher.generate_content')
      end
      expect(dispatcher.dispatch_with_gate(intent: intent)).to include(reason: :no_content)
      expect(adapter).not_to have_received(:deliver)
    end

    it 'does not hide invalid call signatures' do
      allow(Legion::LLM).to receive(:started?).and_return(true)
      allow(Legion::LLM).to receive(:chat).and_raise(ArgumentError, 'bad keyword')
      expect { dispatcher.dispatch_with_gate(intent: intent) }.to raise_error(ArgumentError, 'bad keyword')
    end

    it 'rejects incomplete or non-assistant replies' do
      replies = [response.with(stop: { reason: :max_tokens }),
                 response.with(message: { role: :user, content: 'not a reply' }), { content: 'legacy' }]
      replies.each do |value|
        allow(Legion::LLM).to receive(:chat).and_return(value)
        expect(dispatcher.dispatch_with_gate(intent: intent)).to include(dispatched: false, reason: :no_content)
      end
      expect(adapter).not_to have_received(:deliver)
    end

    it 'accepts a completed assistant reply after canonical tool use' do
      allow(Legion::LLM).to receive(:chat).and_return(response.with(tools: [{ name: 'legion.lookup',
                                                                              source: :registry }]))
      expect(dispatcher.dispatch_with_gate(intent: intent)).to include(dispatched: true)
      expect(adapter).to have_received(:deliver).once
    end

    it 'refuses a blocked owner before rendering or generation' do
      expect(dispatcher.log).not_to receive(:unknown)
      Legion::Gaia::BondRegistry.record_bond_state!(identity: 'owner', state: :revoked)
      expect(dispatcher.dispatch_with_gate(intent: intent)).to include(dispatched: false)
      expect(Legion::LLM).not_to have_received(:chat)
      expect(adapter).not_to have_received(:translate_outbound)
    end

    it 'rechecks the exact binding after generation' do
      allow(Legion::LLM).to receive(:chat) do
        Legion::Gaia::BondRegistry.record_bond_state!(identity: 'owner', state: :revoked)
        response
      end
      expect(dispatcher.dispatch_with_gate(intent: intent)).to include(dispatched: false)
      expect(adapter).not_to have_received(:deliver)
    end

    it 'never selects another channel when a registered adapter stops' do
      allow(adapter).to receive(:started?).and_return(false)
      expect(dispatcher.dispatch_with_gate(intent: intent)).to include(reason: :stale_reply)
      expect(Legion::LLM).not_to have_received(:chat)
    end

    it 'keeps the delivery ID and dismissal scoped to their owner and channel' do
      receipt = { identity: 'owner', channel_id: :teams, delivery_id: 'native-1' }
      expect(dispatcher.record_ignored!(**receipt)).to be(false)
      expect(dispatcher.dispatch_with_gate(intent: intent)).to include(dispatched: true)
      expect(dispatcher.record_ignored!(**receipt, identity: 'other')).to be(false)
      expect(dispatcher.record_ignored!(**receipt)).to be(true)
      expect(dispatcher.record_ignored!(**receipt)).to be(false)
      dispatcher.instance_variable_get(:@dispatch_log).first[:at] = Time.now.utc - 7201
      expect(dispatcher.can_dispatch?(identity: 'owner', channel_id: :teams)).to be(false)
      expect(dispatcher.can_dispatch?(identity: 'owner', channel_id: :slack)).to be(true)
      expect(dispatcher.can_dispatch?(identity: 'other', channel_id: :teams)).to be(true)
    end

    context 'with registered primary and channel identities' do
      before do
        Legion::Gaia::BondRegistry.register(identity: 'primary-only', bond: :partner, priority: :primary, strength: 0.8)
        Legion::Gaia::BondRegistry.register(identity: 'other', bond: :partner, preferred_channel: :teams,
                                            channel_identity: 'U_PREFERRED', strength: 0.8)
      end

      it 'keeps the original operator destination regardless of priority and channel identity' do
        expect(Legion::Gaia::BondRegistry).not_to receive(:partner_entry)
        expect(dispatcher.dispatch_with_gate(intent: intent)).to include(user_id: 'owner', channel_id: :teams)
        expect(adapter).to have_received(:deliver).with(hash_including(conversation_id: 'room'))
      end

      it 'does not replace a missing binding with a principal string' do
        expect(dispatcher.dispatch_with_gate(intent: intent.except(:identity))).to include(reason: :no_bound_reply)
        expect(Legion::LLM).not_to have_received(:chat)
      end

      it 'does not substitute the preferred channel or last channel for missing input' do
        Legion::Gaia::BondRegistry.record_channel(identity: 'other', channel_id: :slack)
        expect(dispatcher.dispatch_with_gate(intent: intent.except(:channel_id))).to include(dispatched: false)
        expect(Legion::LLM).not_to have_received(:chat)
      end

      it 'does not resolve an unrelated target user as a recipient' do
        expect(dispatcher.dispatch_with_gate(intent: intent.merge(target_user: 'U_PREFERRED')))
          .to include(dispatched: false)
        expect(Legion::LLM).not_to have_received(:chat)
      end
    end

    %i[identity tenant_id conversation_id in_reply_to channel_id].each do |field|
      it "declines a different #{field} before choosing a destination" do
        expect(dispatcher.dispatch_with_gate(intent: intent.merge(field => 'other'))).to include(dispatched: false)
        expect(Legion::LLM).not_to have_received(:chat)
        expect(adapter).not_to have_received(:deliver)
      end
    end

    it 'surfaces a missing required registry dependency' do
      RSpec::Mocks.with_temporary_scope do
        hide_const('Legion::Gaia::BondRegistry')
        expect { dispatcher.dispatch_with_gate(intent: intent) }.to raise_error(NameError, /BondRegistry/)
      end
    end
  end
end
