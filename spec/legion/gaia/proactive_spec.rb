# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Gaia::Proactive do
  let(:channel_registry) { instance_double(Legion::Gaia::ChannelRegistry) }
  let(:output_router) { instance_double(Legion::Gaia::OutputRouter) }
  let(:cli_adapter) { instance_double(Legion::Gaia::ChannelAdapter) }

  before do
    allow(Legion::Gaia).to receive(:channel_registry).and_return(channel_registry)
    allow(Legion::Gaia).to receive(:output_router).and_return(output_router)
  end

  def register_proactive_adapter(reply:, active: true)
    registry = Legion::Gaia::ChannelRegistry.new
    adapter = instance_double(Legion::Gaia::Channels::TeamsAdapter, channel_id: :teams, started?: active)
    allow(adapter).to receive(:deliver_proactive).and_return(reply)
    registry.register(adapter: adapter)
    allow(Legion::Gaia).to receive(:channel_registry).and_return(registry)
    adapter
  end

  { send_message: :sent, send_to_user: :sent, start_conversation: :started }.each do |operation, flag|
    context "when confirming #{operation}" do
      let(:target) { { channel_id: :teams, content: 'fixture', user_id: 'recipient' } }

      it 'does not invoke a stopped adapter' do
        adapter = register_proactive_adapter(reply: true, active: false)
        expect(described_class.public_send(operation, **target)).to include(flag => false, reason: :adapter_stopped)
        expect(adapter).not_to have_received(:deliver_proactive)
      end

      it 'refuses a replaced adapter before either callback runs' do
        original = register_proactive_adapter(reply: true)
        registry = Legion::Gaia.channel_registry
        replacement = instance_double(Legion::Gaia::Channels::TeamsAdapter, channel_id: :teams, started?: true)
        allow(registry).to receive(:adapter_for).with(:teams).and_return(original, replacement)
        expect(replacement).not_to receive(:deliver_proactive)
        expect(described_class.public_send(operation, **target)).to include(flag => false, reason: :binding_changed)
        expect(original).not_to have_received(:deliver_proactive)
      end

      it 'reports failure or pending delivery without a second attempt' do
        replies = [false, nil, {}, { ok: false }, { success: false }, { accepted: true },
                   { status: 500, result: {}, source_persisted: true },
                   { accepted: false, success: true }, { started: false, sent: true }, { queued: true, success: true },
                   { accepted: true, pending: true, success: true }, { status: '202' }, { status: 202, result: {} },
                   { sent: true, status: 500 }, { sent: true, delivered: false }, { status: :queued }]
        replies.each do |reply|
          adapter = register_proactive_adapter(reply: reply)
          expect(described_class.public_send(operation, **target)).to include(flag => false, delivered: false)
          expect(adapter).to have_received(:deliver_proactive).once
        end
      end

      it 'accepts a successful Teams send without returning the response body' do
        adapter = register_proactive_adapter(reply: { status: 201, result: { id: 'message' }, source_persisted: false })
        result = described_class.public_send(operation, **target)
        expect(result).to include(flag => true, delivered: true)
        expect(result).not_to have_key(:result)
        expect(adapter).to have_received(:deliver_proactive).once
      end
    end
  end

  describe '.send_message' do
    it 'returns error when channel registry unavailable' do
      allow(Legion::Gaia).to receive(:channel_registry).and_return(nil)
      result = described_class.send_message(channel_id: :teams, content: 'hello')
      expect(result[:error]).to include('channel registry not available')
    end

    it 'returns error for unknown channel' do
      allow(channel_registry).to receive(:adapter_for).with(:unknown).and_return(nil)
      result = described_class.send_message(channel_id: :unknown, content: 'test')
      expect(result[:error]).to include('no adapter')
    end

    it 'reports the transport exception while keeping the delivery result minimal' do
      allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(cli_adapter)
      allow(channel_registry).to receive(:deliver).and_raise(IOError, 'private payload')
      expect(described_class).to receive(:handle_exception) do |error, level:, operation:, **context|
        expect(error).to be_a(IOError)
        expect(error.cause).to be_nil
        expect(error.message).to eq('private payload')
        expect(context).to be_empty
        expect(level).to eq(:error)
        expect(operation).to eq('gaia.proactive.send_message')
      end
      result = described_class.send_message(channel_id: :cli, content: 'private payload', user_id: 'owner')
      expect(result).to eq(error: :delivery_failed)
    end

    it 'propagates programming errors raised during delivery' do
      allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(cli_adapter)
      allow(channel_registry).to receive(:deliver).and_raise(FrozenError, 'immutable queue')
      expect { described_class.send_message(channel_id: :cli, content: 'hello') }
        .to raise_error(FrozenError, 'immutable queue')
    end

    it 'delivers message through registry' do
      allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(cli_adapter)
      allow(channel_registry).to receive(:deliver).and_return({ delivered: true, channel_id: :cli })

      result = described_class.send_message(channel_id: :cli, content: 'hello')
      expect(result[:sent]).to be true
      expect(result[:channel]).to eq(:cli)
    end

    it 'propagates failed registry delivery results' do
      allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(cli_adapter)
      allow(channel_registry).to receive(:deliver).and_return({ delivered: false, reason: :adapter_stopped })

      result = described_class.send_message(channel_id: :cli, content: 'hello')
      expect(result[:sent]).to be false
      expect(result[:delivered]).to be false
      expect(result[:reason]).to eq(:adapter_stopped)
      expect(result[:channel]).to eq(:cli)
    end
  end

  describe '.send_to_user' do
    it 'preserves the active CLI send and reports partial failure when another adapter stopped' do
      stopped = register_proactive_adapter(reply: true, active: false)
      cli = Legion::Gaia::Channels::CliAdapter.new
      cli.start
      Legion::Gaia.channel_registry.register(adapter: cli)
      result = described_class.send_to_user(user_id: 'recipient', content: 'fixture')
      expect(result).to include(sent: false, reason: :partial_failure)
      expect(result.dig(:results, :teams)).to include(sent: false, reason: :adapter_stopped)
      expect(result.dig(:results, :cli)).to include(sent: true)
      expect(cli.drain_output).to eq(['fixture'])
      expect(stopped).not_to have_received(:deliver_proactive)
    end

    context 'with explicit channel_id' do
      it 'returns error when registry unavailable' do
        allow(Legion::Gaia).to receive(:channel_registry).and_return(nil)
        result = described_class.send_to_user(user_id: 'u1', content: 'hi', channel_id: :cli)
        expect(result[:error]).to include('channel registry not available')
      end

      it 'returns error when adapter not found' do
        allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(nil)
        result = described_class.send_to_user(user_id: 'u1', content: 'hi', channel_id: :cli)
        expect(result[:error]).to include('no adapter')
      end

      it 'uses deliver_proactive when adapter supports it' do
        register_proactive_adapter(reply: { ok: true })

        result = described_class.send_to_user(user_id: 'u1', content: 'hi', channel_id: :teams)
        expect(result[:sent]).to be true
        expect(result[:user_id]).to eq('u1')
      end

      it 'falls back to registry deliver when adapter lacks deliver_proactive' do
        allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(cli_adapter)
        allow(cli_adapter).to receive(:respond_to?).with(:deliver_proactive).and_return(false)
        allow(channel_registry).to receive(:deliver).and_return({ delivered: true })

        result = described_class.send_to_user(user_id: 'u1', content: 'hi', channel_id: :cli)
        expect(result[:sent]).to be true
      end

      it 'returns failed registry delivery results when fallback delivery fails' do
        allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(cli_adapter)
        allow(cli_adapter).to receive(:respond_to?).with(:deliver_proactive).and_return(false)
        allow(channel_registry).to receive(:deliver).and_return({ delivered: false, reason: :adapter_stopped })

        result = described_class.send_to_user(user_id: 'u1', content: 'hi', channel_id: :cli)
        expect(result[:sent]).to be false
        expect(result[:reason]).to eq(:adapter_stopped)
      end

      it 'passes through error from deliver_proactive' do
        register_proactive_adapter(reply: { error: :no_service_url })

        result = described_class.send_to_user(user_id: 'u1', content: 'hi', channel_id: :teams)
        expect(result[:error]).to eq(:no_service_url)
      end
    end

    context 'without channel_id (try all channels)' do
      it 'returns error when no active channels' do
        allow(channel_registry).to receive(:active_channels).and_return([])
        result = described_class.send_to_user(user_id: 'u1', content: 'hi')
        expect(result[:error]).to eq('no active channels')
      end

      it 'delivers to all active channels and returns results hash' do
        allow(channel_registry).to receive(:active_channels).and_return([:cli])
        allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(cli_adapter)
        allow(cli_adapter).to receive(:respond_to?).with(:deliver_proactive).and_return(false)
        allow(channel_registry).to receive(:deliver).and_return({ delivered: true })

        result = described_class.send_to_user(user_id: 'u1', content: 'hi')
        expect(result[:sent]).to be true
        expect(result[:results]).to have_key(:cli)
      end

      it 'returns partial failure when one channel fails' do
        allow(channel_registry).to receive(:active_channels).and_return(%i[cli teams])
        allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(cli_adapter)
        allow(channel_registry).to receive(:adapter_for).with(:teams).and_return(nil)
        allow(cli_adapter).to receive(:respond_to?).with(:deliver_proactive).and_return(false)
        allow(channel_registry).to receive(:deliver).and_return({ delivered: true })

        result = described_class.send_to_user(user_id: 'u1', content: 'hi')
        expect(result[:sent]).to be false
        expect(result[:reason]).to eq(:partial_failure)
        expect(result.dig(:results, :teams, :reason)).to eq(:no_adapter)
      end
    end
  end

  describe '.send_notification' do
    it 'returns error when registry unavailable' do
      allow(Legion::Gaia).to receive(:channel_registry).and_return(nil)
      result = described_class.send_notification(content: 'alert')
      expect(result[:error]).to include('channel registry not available')
    end

    it 'returns error when output_router unavailable' do
      allow(Legion::Gaia).to receive(:output_router).and_return(nil)
      allow(channel_registry).to receive(:active_channels).and_return([])
      result = described_class.send_notification(content: 'alert')
      expect(result[:error]).to include('output router not available')
    end

    it 'routes through output_router respecting priority' do
      allow(channel_registry).to receive(:active_channels).and_return([:cli])
      allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(cli_adapter)
      allow(output_router).to receive(:route).and_return({ delivered: true })

      result = described_class.send_notification(content: 'urgent msg', priority: :urgent)
      expect(result[:cli]).to eq({ delivered: true })
    end

    it 'routes to specific channel when channel_id given' do
      allow(channel_registry).to receive(:adapter_for).with(:teams).and_return(cli_adapter)
      allow(output_router).to receive(:route).and_return({ delivered: true })

      result = described_class.send_notification(content: 'msg', channel_id: :teams)
      expect(result[:teams]).to eq({ delivered: true })
    end

    it 'returns explicit failure results for channels with no adapter' do
      allow(channel_registry).to receive(:active_channels).and_return(%i[cli teams])
      allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(cli_adapter)
      allow(channel_registry).to receive(:adapter_for).with(:teams).and_return(nil)
      allow(output_router).to receive(:route).and_return({ delivered: true })

      result = described_class.send_notification(content: 'msg')
      expect(result).to have_key(:cli)
      expect(result.dig(:teams, :delivered)).to be false
      expect(result.dig(:teams, :reason)).to eq(:no_adapter)
    end

    it 'passes priority in frame metadata' do
      allow(channel_registry).to receive(:active_channels).and_return([:cli])
      allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(cli_adapter)

      captured_frame = nil
      allow(output_router).to receive(:route) { |output_frame:, **|
        captured_frame = output_frame
        { delivered: true }
      }

      described_class.send_notification(content: 'critical msg', priority: :critical)
      expect(captured_frame.metadata[:priority]).to eq(:critical)
    end
  end

  describe '.start_conversation' do
    it 'returns error when registry unavailable' do
      allow(Legion::Gaia).to receive(:channel_registry).and_return(nil)
      result = described_class.start_conversation(channel_id: :teams, user_id: 'u1', content: 'hi')
      expect(result[:error]).to include('channel registry not available')
    end

    it 'returns error when adapter not found' do
      allow(channel_registry).to receive(:adapter_for).with(:teams).and_return(nil)
      result = described_class.start_conversation(channel_id: :teams, user_id: 'u1', content: 'hi')
      expect(result[:error]).to include('no adapter')
    end

    it 'uses deliver_proactive when adapter supports it' do
      register_proactive_adapter(reply: { ok: true })

      result = described_class.start_conversation(channel_id: :teams, user_id: 'u1', content: 'hi')
      expect(result[:started]).to be true
      expect(result[:channel]).to eq(:teams)
      expect(result[:user_id]).to eq('u1')
    end

    it 'passes error through from deliver_proactive' do
      register_proactive_adapter(reply: { error: :no_service_url })

      result = described_class.start_conversation(channel_id: :teams, user_id: 'u1', content: 'hi')
      expect(result[:error]).to eq(:no_service_url)
    end

    it 'falls back to registry deliver when adapter lacks deliver_proactive' do
      allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(cli_adapter)
      allow(cli_adapter).to receive(:respond_to?).with(:deliver_proactive).and_return(false)
      allow(channel_registry).to receive(:deliver).and_return({ delivered: true })

      result = described_class.start_conversation(channel_id: :cli, user_id: 'u1', content: 'hi')
      expect(result[:started]).to be true
    end

    it 'returns failed fallback delivery results when registry delivery fails' do
      allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(cli_adapter)
      allow(cli_adapter).to receive(:respond_to?).with(:deliver_proactive).and_return(false)
      allow(channel_registry).to receive(:deliver).and_return({ delivered: false, reason: :adapter_stopped })

      result = described_class.start_conversation(channel_id: :cli, user_id: 'u1', content: 'hi')
      expect(result[:started]).to be false
      expect(result[:reason]).to eq(:adapter_stopped)
      expect(result[:channel]).to eq(:cli)
    end
  end

  describe '.broadcast' do
    it 'sends to all active channels' do
      allow(channel_registry).to receive(:active_channels).and_return([])
      result = described_class.broadcast(content: 'test')
      expect(result).to eq({})
    end

    it 'sends to specified channels' do
      allow(channel_registry).to receive(:adapter_for).with(:cli).and_return(nil)
      result = described_class.broadcast(content: 'test', channels: [:cli])
      expect(result[:cli][:error]).to include('no adapter')
    end

    it 'returns error when registry unavailable' do
      allow(Legion::Gaia).to receive(:channel_registry).and_return(nil)
      result = described_class.broadcast(content: 'test')
      expect(result[:error]).to include('channel registry not available')
    end
  end
end
