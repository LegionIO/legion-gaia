# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'net/http'
require 'openssl'
require 'timeout'
require 'uri'
require 'legion/logging/helper'
require 'legion/gaia/channel_adapter'
require 'legion/gaia/input_frame'
require 'legion/gaia/channels/slack/signing_verifier'
require 'legion/gaia/channels/slack/webhook_handler'

module Legion
  module Gaia
    module Channels
      class SlackAdapter < Legion::Gaia::ChannelAdapter
        include Legion::Logging::Helper

        CAPABILITIES = %i[rich_text threads reactions mentions file_attachment].freeze

        attr_reader :signing_secret, :bot_token

        def self.from_settings(options = nil, settings: options, **)
          channel = settings[:channels][:slack]
          return nil unless channel[:enabled] == true

          new(
            signing_secret: channel[:signing_secret],
            bot_token: channel[:bot_token],
            default_webhook: channel[:default_webhook]
          )
        end

        def initialize(signing_secret: nil, bot_token: nil, default_webhook: nil)
          super(channel_id: :slack, capabilities: CAPABILITIES)
          @signing_secret = signing_secret
          @bot_token = bot_token
          @default_webhook = default_webhook
        end

        def translate_inbound(input = nil, raw_input: input, auth_context: {}, event_id: nil, **)
          return nil unless raw_input.is_a?(Hash)

          event = raw_input['event'] || raw_input[:event] || raw_input
          return nil unless event.is_a?(Hash)

          team_id = event['team'] || event[:team] || raw_input['team_id'] || raw_input[:team_id]
          user = event['user'] || event[:user]
          metadata = build_slack_metadata(event)
          if event_id
            # Keep Slack's event retry key independent of the native message timestamp.
            # Two different conversations can have a thread with the same timestamp.
            metadata[:event_key] = Digest::SHA256.hexdigest(Legion::JSON.dump(['slack', team_id, event_id]))
            metadata[:conversation_id] = metadata.values_at(:slack_channel, :slack_thread_ts).compact.join(':')
          end
          Legion::Gaia::InputFrame.new(
            content: strip_bot_mention(event['text'] || event[:text] || ''),
            channel_id: :slack,
            content_type: :text,
            channel_capabilities: CAPABILITIES,
            device_context: { platform: :desktop, input_method: :keyboard },
            auth_context: { user_id: user, team_id: team_id }.merge(auth_context),
            metadata: metadata
          )
        end

        def translate_outbound(frame = nil, output_frame: frame, **)
          content = output_frame.content.to_s
          thread_ts = output_frame.metadata[:slack_thread_ts]
          channel = output_frame.metadata[:slack_channel]

          result = { text: content }
          result[:thread_ts] = thread_ts if thread_ts
          # A reply with a lost destination cannot fall through to a configured webhook.
          result[:channel] = channel if channel || output_frame.in_reply_to
          result
        end

        def deliver(rendered = nil, rendered_content: rendered, webhook: nil, **)
          if rendered_content.is_a?(Hash) && rendered_content.key?(:channel)
            destination = rendered_content[:channel]
            return { error: :no_target_channel } unless destination.is_a?(String) && !destination.strip.empty?

            return deliver_via_api(rendered_content)
          end

          target_webhook = webhook || @default_webhook
          log.info(
            'SlackAdapter delivering ' \
            "mode=#{@bot_token && !target_webhook ? 'api' : 'webhook'} channel=#{channel_id}"
          )
          return deliver_via_api(rendered_content) if @bot_token && !target_webhook

          deliver_via_webhook(rendered_content, target_webhook)
        end

        def deliver_proactive(frame = nil, output_frame: frame, **)
          user_id = output_frame.metadata[:target_user]
          return { error: :no_target_user } unless user_id

          dm_result = open_dm(user_id: user_id)
          return dm_result if dm_result.is_a?(Hash) && dm_result[:error]

          channel = dm_result[:channel_id]
          rendered = translate_outbound(output_frame: output_frame).merge(channel: channel)
          log.info('SlackAdapter proactive delivery')
          deliver_via_api_to_channel(rendered)
        end

        def open_dm(user_id:, **)
          return { error: :no_bot_token } unless @bot_token
          return { error: :slack_runner_not_available } unless slack_runner_available?

          result = Legion::Extensions::Slack::Runners::Chat.open_dm(
            user_id: user_id,
            token: @bot_token
          )
          return result if result.is_a?(Hash) && result[:error]

          channel_id = result[:channel_id] || result['channel']&.dig('id') || result['channel']
          log.info('SlackAdapter opened DM')
          { channel_id: channel_id }
        rescue IOError, SystemCallError, Timeout::Error, SocketError => e
          handle_exception(e, level: :warn, operation: 'gaia.channels.slack_adapter.open_dm')
          { error: :open_dm_failed, message: 'Slack DM unavailable' }
        end

        def verify_request(signing_secret: nil, timestamp: nil, body: nil, signature: nil, **)
          secret = signing_secret || @signing_secret
          return { valid: false, error: :no_signing_secret } unless secret

          Legion::Gaia::Channels::Slack::SigningVerifier.verify(
            signing_secret: secret,
            timestamp: timestamp,
            body: body,
            signature: signature
          )
        end

        private

        def build_slack_metadata(event)
          {
            source_type: :human_direct,
            salience: 0.9,
            slack_channel: event['channel'] || event[:channel],
            slack_ts: event['ts'] || event[:ts],
            slack_thread_ts: event['thread_ts'] || event[:thread_ts],
            conversation_id: event['thread_ts'] || event[:thread_ts] || event['channel'] || event[:channel],
            exchange_id: event['ts'] || event[:ts],
            event_type: event['type'] || event[:type]
          }
        end

        def strip_bot_mention(text)
          text.gsub(/<@[A-Z0-9]+>/, '').strip
        end

        def deliver_via_webhook(content, webhook)
          unless slack_runner_available?
            log.error('SlackAdapter deliver_via_webhook failed error=slack_runner_not_available')
            return { error: :slack_runner_not_available,
                     message: 'lex-slack Chat runner not loaded' }
          end

          message = content.is_a?(Hash) ? content[:text] : content.to_s
          log.info("SlackAdapter delivering via webhook message_length=#{message.length}")
          Legion::Extensions::Slack::Runners::Chat.send(message: message, webhook: webhook)
        end

        def deliver_via_api(content)
          return { error: :no_bot_token } unless @bot_token

          text = content.is_a?(Hash) ? content[:text] : content.to_s
          channel = content.is_a?(Hash) && content[:channel]
          return { error: :no_target_channel } unless channel

          post_to_slack_api(channel: channel, text: text, thread_ts: content[:thread_ts])
        end

        def post_to_slack_api(channel:, text:, thread_ts: nil)
          uri = URI('https://slack.com/api/chat.postMessage')
          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = true

          request = Net::HTTP::Post.new(uri.path)
          request['Authorization'] = "Bearer #{@bot_token}"
          request['Content-Type'] = 'application/json'
          request.body = Legion::JSON.dump({ channel: channel, text: text, thread_ts: thread_ts }.compact)

          response = http.request(request)
          unless /\A2\d{2}\z/.match?(response.code.to_s)
            return { delivered: false, error: :http_error, status: response.code.to_i }
          end

          parsed = Legion::JSON.load(response.body)
          return { error: :invalid_response } unless parsed.is_a?(Hash)

          if parsed[:ok] == true
            log.info('SlackAdapter delivered via API')
            { delivered: true, ts: parsed[:ts] }
          else
            log.error('SlackAdapter API delivery failed')
            { error: parsed[:error] || :unknown_error }
          end
        rescue IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError,
               Net::ProtocolError, Net::HTTPBadResponse, Legion::JSON::ParseError => e
          handle_exception(e, level: :warn, operation: 'gaia.channels.slack_adapter.post_to_slack_api')
          { error: :network_error, message: 'Slack delivery failed' }
        end

        def deliver_via_api_to_channel(content)
          unless slack_runner_available?
            log.error('SlackAdapter deliver_via_api_to_channel failed error=slack_runner_not_available')
            return { error: :slack_runner_not_available,
                     message: 'lex-slack Chat runner not loaded' }
          end

          message = content.is_a?(Hash) ? content[:text] : content.to_s
          channel = content.is_a?(Hash) ? content[:channel] : nil
          log.info("SlackAdapter sending proactive API message channel=#{channel}")
          Legion::Extensions::Slack::Runners::Chat.send(
            message: message,
            channel: channel,
            token: @bot_token
          )
        end

        # lex-slack is an optional webhook and direct-messaging integration.
        def slack_runner_available?
          defined?(Legion::Extensions::Slack::Runners::Chat)
        end
      end
    end
  end
end
