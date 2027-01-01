# frozen_string_literal: true

RSpec.describe Legion::Gaia::Channels::SlackAdapter do
  subject(:adapter) { described_class.new(signing_secret: 'test-secret', default_webhook: '/services/T/B/x') }

  let(:slack_event) do
    {
      'type' => 'message',
      'text' => 'hello bot',
      'user' => 'U12345',
      'channel' => 'C67890',
      'team' => 'T11111',
      'ts' => '1234567890.123456',
      'thread_ts' => nil
    }
  end

  describe '#initialize' do
    it 'sets channel_id to :slack' do
      expect(adapter.channel_id).to eq(:slack)
    end

    it 'has Slack capabilities' do
      expect(adapter.capabilities).to include(:rich_text, :threads, :reactions, :mentions)
    end

    it 'stores signing_secret' do
      expect(adapter.signing_secret).to eq('test-secret')
    end
  end

  describe '#translate_inbound' do
    it 'creates an InputFrame from Slack event' do
      frame = adapter.translate_inbound(raw_input: slack_event)
      expect(frame).to be_a(Legion::Gaia::InputFrame)
      expect(frame.content).to eq('hello bot')
      expect(frame.channel_id).to eq(:slack)
      expect(frame.metadata[:source_type]).to eq(:human_direct)
    end

    it 'extracts auth context' do
      frame = adapter.translate_inbound(raw_input: slack_event)
      expect(frame.auth_context[:user_id]).to eq('U12345')
      expect(frame.auth_context[:team_id]).to eq('T11111')
      expect(frame.authenticated_identity).to eq('slack:T11111:U12345')
    end

    it 'extracts Slack metadata' do
      frame = adapter.translate_inbound(raw_input: slack_event)
      expect(frame.metadata[:slack_channel]).to eq('C67890')
      expect(frame.metadata[:slack_ts]).to eq('1234567890.123456')
    end

    it 'preserves the thread and exchange without sharing identities across teams' do
      frame = adapter.translate_inbound(raw_input: slack_event.merge('thread_ts' => 'thread-1'))
      other = adapter.translate_inbound(raw_input: slack_event.merge('team' => 'T22222'))
      expect(frame.to_signal).to include(conversation_id: 'thread-1', exchange_id: '1234567890.123456')
      expect(other.authenticated_identity).not_to eq(frame.authenticated_identity)
      mapped = adapter.translate_inbound(raw_input: slack_event, auth_context: { principal_id: 'principal-a' })
      expect(mapped.authenticated_identity).to eq('principal-a')
    end

    it 'retains the team scope from a verified Events API envelope' do
      envelope = { 'team_id' => 'T22222', 'event' => slack_event.except('team') }
      expect(adapter.translate_inbound(raw_input: envelope).authenticated_identity).to eq('slack:T22222:U12345')
    end

    it 'strips bot mentions' do
      event = slack_event.merge('text' => '<@U999BOT> hello bot')
      frame = adapter.translate_inbound(raw_input: event)
      expect(frame.content).to eq('hello bot')
    end

    it 'returns nil for non-hash input' do
      expect(adapter.translate_inbound(raw_input: 'not a hash')).to be_nil
      expect(adapter.translate_inbound(raw_input: nil)).to be_nil
    end
  end

  describe '#translate_outbound' do
    it 'converts OutputFrame to Slack message hash' do
      frame = Legion::Gaia::OutputFrame.new(content: 'hello', channel_id: :slack)
      result = adapter.translate_outbound(output_frame: frame)
      expect(result[:text]).to eq('hello')
    end

    it 'includes thread_ts when present in metadata' do
      frame = Legion::Gaia::OutputFrame.new(
        content: 'reply',
        channel_id: :slack,
        metadata: { slack_thread_ts: '123.456', slack_channel: 'C67890' }
      )
      result = adapter.translate_outbound(output_frame: frame)
      expect(result[:thread_ts]).to eq('123.456')
      expect(result[:channel]).to eq('C67890')
    end
  end

  describe '#deliver' do
    it 'returns error when lex-slack not loaded' do
      result = adapter.deliver(rendered_content: { text: 'hello' })
      expect(result[:error]).to eq(:slack_runner_not_available)
    end

    it 'never replaces an explicit channel destination with the default webhook' do
      expect(adapter.deliver(rendered_content: { text: 'private', channel: 'C67890' })).to eq({ error: :no_bot_token })
    end

    it 'withholds a reply if its bound destination is missing instead of delivering to a default webhook' do
      frame = Legion::Gaia::OutputFrame.new(content: 'reply', channel_id: :slack, in_reply_to: 'lost')
      rendered = adapter.translate_outbound(output_frame: frame)
      expect(adapter.deliver(rendered_content: rendered)).to eq(error: :no_target_channel)
    end

    context 'with bot_token and no webhook (Fix 3: deliver_via_api)' do
      subject(:adapter) { described_class.new(bot_token: 'xoxb-test') }

      let(:mock_http) { instance_double(Net::HTTP) }
      let(:mock_response) { instance_double(Net::HTTPResponse, code: '200') }

      before do
        allow(Net::HTTP).to receive(:new).and_return(mock_http)
        allow(mock_http).to receive(:use_ssl=)
        allow(mock_http).to receive(:request).and_return(mock_response)
      end

      it 'posts to Slack API and returns delivered with ts on success' do
        allow(mock_response).to receive(:body)
          .and_return(Legion::JSON.dump({ ok: true, ts: '1234567890.000001' }))
        result = adapter.deliver(rendered_content: { text: 'hello', channel: 'C67890' })
        expect(result[:delivered]).to be true
        expect(result[:ts]).to eq('1234567890.000001')
      end

      it 'returns error key from API on failure' do
        allow(mock_response).to receive(:body)
          .and_return(Legion::JSON.dump({ ok: false, error: 'channel_not_found' }))
        result = adapter.deliver(rendered_content: { text: 'hello', channel: 'C67890' })
        expect(result[:error]).to eq('channel_not_found')
      end

      it 'does not acknowledge a non-2xx response or consume its untrusted payload' do
        allow(mock_response).to receive(:code).and_return('503')
        expect(mock_response).not_to receive(:body)
        result = adapter.deliver(rendered_content: { text: 'hello', channel: 'C67890' })
        expect(result).to eq(delivered: false, error: :http_error, status: 503)
      end

      it 'requires an explicit positive Slack acknowledgment even for a 2xx response' do
        allow(mock_response).to receive(:body).and_return(Legion::JSON.dump({ ok: 'false' }))
        result = adapter.deliver(rendered_content: { text: 'hello', channel: 'C67890' })
        expect(result[:error]).to eq(:unknown_error)
      end

      it 'returns network_error on exception' do
        allow(mock_http).to receive(:request).and_raise(Errno::ECONNREFUSED, 'private request')
        expect(adapter).to receive(:handle_exception) do |error, level:, operation:, **|
          expect(error).to be_a(Errno::ECONNREFUSED)
          expect(error.message).to include('private request')
          expect(level).to eq(:warn)
          expect(operation).to eq('gaia.channels.slack_adapter.post_to_slack_api')
        end
        result = adapter.deliver(rendered_content: { text: 'hello', channel: 'C67890' })
        expect(result[:error]).to eq(:network_error)
        expect(result[:message]).to eq('Slack delivery failed')
      end

      it 'propagates programming errors at the API boundary' do
        allow(mock_http).to receive(:request).and_raise(NoMethodError, 'missing method')
        expect { adapter.deliver(rendered_content: { text: 'hello', channel: 'C67890' }) }
          .to raise_error(NoMethodError, 'missing method')
      end

      it 'does not guess a channel when a destination is missing' do
        expect(mock_http).not_to receive(:request)
        expect(adapter.deliver(rendered_content: { text: 'private' })).to eq({ error: :no_target_channel })
      end

      it 'sends the exact destination and thread to the provider boundary' do
        allow(mock_response).to receive(:body).and_return(Legion::JSON.dump({ ok: true, ts: 'receipt' }))
        expect(mock_http).to receive(:request) do |request|
          expect(Legion::JSON.load(request.body)).to eq(channel: 'C67890', text: 'reply', thread_ts: 'thread-1')
          mock_response
        end
        result = adapter.deliver(rendered_content: { text: 'reply', channel: 'C67890', thread_ts: 'thread-1' })
        expect(result[:delivered]).to be true
      end
    end
  end

  describe '#verify_request' do
    it 'returns error when no signing secret' do
      adapter_no_secret = described_class.new
      result = adapter_no_secret.verify_request(timestamp: '123', body: 'x', signature: 'v0=abc')
      expect(result[:error]).to eq(:no_signing_secret)
    end

    it 'delegates to SigningVerifier' do
      result = adapter.verify_request(
        timestamp: Time.now.to_i.to_s,
        body: 'test-body',
        signature: 'v0=wrong'
      )
      expect(result[:error]).to eq(:signature_mismatch)
    end
  end

  describe '#open_dm' do
    it 'returns error when no bot_token configured' do
      result = adapter.open_dm(user_id: 'U12345')
      expect(result[:error]).to eq(:no_bot_token)
    end

    it 'returns error when slack runner not available' do
      adapter_with_token = described_class.new(bot_token: 'xoxb-test')
      result = adapter_with_token.open_dm(user_id: 'U12345')
      expect(result[:error]).to eq(:slack_runner_not_available)
    end

    context 'with bot_token and runner available' do
      subject(:adapter_with_token) { described_class.new(bot_token: 'xoxb-test') }

      before do
        chat_stub = double('Chat')
        stub_const('Legion::Extensions::Slack::Runners::Chat', chat_stub)
        allow(chat_stub).to receive(:open_dm).with(user_id: 'U12345', token: 'xoxb-test')
                                             .and_return({ channel_id: 'D12345' })
      end

      it 'returns channel_id on success' do
        result = adapter_with_token.open_dm(user_id: 'U12345')
        expect(result[:channel_id]).to eq('D12345')
      end
    end
  end

  describe '#deliver_proactive' do
    it 'returns error when no target_user in frame metadata' do
      frame = Legion::Gaia::OutputFrame.new(content: 'hi', channel_id: :slack)
      result = adapter.deliver_proactive(output_frame: frame)
      expect(result[:error]).to eq(:no_target_user)
    end

    it 'returns error when no bot_token (open_dm fails)' do
      frame = Legion::Gaia::OutputFrame.new(
        content: 'hi',
        channel_id: :slack,
        metadata: { proactive: true, target_user: 'U12345' }
      )
      result = adapter.deliver_proactive(output_frame: frame)
      expect(result[:error]).to eq(:no_bot_token)
    end

    context 'with bot_token and runner available' do
      subject(:adapter_with_token) do
        described_class.new(bot_token: 'xoxb-test', signing_secret: 'test-secret')
      end

      before do
        chat_stub = double('Chat')
        stub_const('Legion::Extensions::Slack::Runners::Chat', chat_stub)
        allow(chat_stub).to receive(:open_dm).with(user_id: 'U12345', token: 'xoxb-test')
                                             .and_return({ channel_id: 'D12345' })
        allow(chat_stub).to receive(:send).and_return({ ok: true })
      end

      it 'opens DM and delivers message' do
        frame = Legion::Gaia::OutputFrame.new(
          content: 'hello user',
          channel_id: :slack,
          metadata: { proactive: true, target_user: 'U12345' }
        )
        result = adapter_with_token.deliver_proactive(output_frame: frame)
        expect(result).to eq({ ok: true })
      end
    end
  end
end
