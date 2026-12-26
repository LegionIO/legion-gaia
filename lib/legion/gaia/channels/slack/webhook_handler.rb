# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/channel_adapter'
require 'legion/gaia/routes'

module Legion
  module Gaia
    module Channels
      module Slack
        # The Events API may also report channel history, edits and app-generated
        # messages. Only a direct human message to this bot is a teaching turn.
        class WebhookHandler
          include Legion::Logging::Helper
          extend Legion::Logging::Helper

          NON_ORIGINAL = %i[subtype bot_id bot_profile bot_user_id app_id edited deleted_ts message previous_message
                            file files attachments forwarded_message thread_broadcast metadata user_profile].freeze
          TIMESTAMP = /\A\d{1,16}\.\d{1,9}\z/
          MEMBER = /\A[UW][A-Z0-9]{1,63}\z/
          QUOTATION = /^[ \t]*(?:>|&gt;|\x60{3}|<blockquote\b|---+ (?:forwarded|original) message)/i

          def self.register(app:, **)
            app.post '/api/channels/slack/webhook' do
              cache_control :private, :no_store
              adapter = Legion::Gaia.channel_registry&.adapter_for(:slack) if gaia_available?
              result = Legion::Gaia::Channels::Slack::WebhookHandler.new(adapter: adapter).handle(
                request_body: request.body.read,
                timestamp: request.env['HTTP_X_SLACK_REQUEST_TIMESTAMP'],
                signature: request.env['HTTP_X_SLACK_SIGNATURE']
              )
              if result[:challenge]
                content_type :json
                Legion::JSON.dump({ challenge: result[:challenge] })
              elsif result[:error]
                json_error(result[:error], 'Slack webhook was not accepted', status_code: result[:status])
              else
                json_response(result[:data], status_code: result[:status])
              end
            end
          end

          def initialize(adapter:, **)
            @adapter = adapter
          end

          def handle(request_body:, timestamp:, signature:, **)
            return { status: 503, error: :slack_unavailable } unless enabled?
            unless signed?(body: request_body, timestamp: timestamp, signature: signature)
              return { status: 401, error: :invalid_signature }
            end

            envelope = parse(body: request_body)
            return { status: 400, error: :invalid_payload } unless envelope.is_a?(Hash)
            return challenge(value: envelope[:challenge]) if envelope[:type] == 'url_verification'
            return skipped(:ignored) unless direct_message?(envelope)

            translate = @adapter.method(:translate_inbound)
            options = {}
            if Legion::Gaia::ChannelAdapter.keyword_argument?(callable: translate, name: :event_id)
              options[:event_id] = envelope[:event_id]
            end
            frame = if Legion::Gaia::ChannelAdapter.keyword_argument?(callable: translate, name: :raw_input)
                      translate.call(raw_input: envelope, **options)
                    else
                      translate.call(envelope, **options)
                    end
            return skipped(:ignored) unless frame && !frame.content.empty?

            result = Legion::Gaia.ingest(input_frame: frame)
            receipt = Legion::Gaia::Routes.ingest_receipt(result: result, frame_id: frame.id)
            return skipped(:duplicate) if receipt[:reason] == :duplicate

            { status: receipt[:status], data: Legion::Gaia::Routes.ingest_data(receipt: receipt) }
          end

          private

          def enabled?
            return false unless @adapter.is_a?(Legion::Gaia::Channels::SlackAdapter) && @adapter.started?
            return false unless Legion::Settings[:gaia][:enabled] == true

            config = Legion::Settings[:gaia][:channels][:slack]
            secret = config[:signing_secret]
            config[:enabled] == true && secret.is_a?(String) && !secret.strip.empty? &&
              secret == @adapter.signing_secret
          end

          def signed?(body:, timestamp:, signature:)
            return false unless body.is_a?(String) && signature.is_a?(String)
            return false unless timestamp.is_a?(String) && timestamp.ascii_only? && timestamp.match?(/\A\d{1,12}\z/)

            @adapter.verify_request(body: body, timestamp: timestamp, signature: signature)[:valid] == true
          end

          def parse(body:)
            Legion::JSON.load(body)
          rescue Legion::JSON::ParseError => e
            error = Legion::JSON::ParseError.new('Invalid Slack event')
            error.set_backtrace(e.backtrace)
            handle_exception(error, level: :warn, operation: :slack_event_parse)
            nil
          end

          def challenge(value:)
            unless value.is_a?(String) && value.bytesize.between?(1, 256) && !value.strip.empty?
              return { status: 400, error: :invalid_challenge }
            end

            { status: 200, challenge: value }
          end

          def skipped(status)
            { status: 200, data: { status: status.to_s, ingested: false, learned: false } }
          end

          def direct_message?(envelope)
            return false unless envelope[:type] == 'event_callback' && !envelope[:is_ext_shared_channel]
            return false unless identifier?(envelope[:event_id], /\AEv[A-Za-z0-9]{1,126}\z/)

            event = envelope[:event]
            return false unless event.is_a?(Hash) && event[:type] == 'message' && event[:channel_type] == 'im'
            return false if event.keys.intersect?(NON_ORIGINAL)
            return false if event.values_at(:is_bot, :is_app_user, :hidden, :is_mpim, :is_ext_shared_channel).any?
            return false if [envelope, event].any? { |row| Legion::Gaia.excluded_turn?(metadata: row) }

            recipient?(envelope, event) && message_keys?(event) && original_text?(event)
          end

          def recipient?(envelope, event)
            team = envelope[:team_id]
            return false unless identifier?(team, /\AT[A-Z0-9]{1,63}\z/)
            return false unless event.values_at(:team, :source_team, :user_team).compact.all?(team)
            return false unless identifier?(event[:user], MEMBER) && event[:user] != 'USLACKBOT'

            # An installation authorized as a user can see conversations between
            # other people. A DM channel alone does not identify the recipient.
            installs = envelope[:authorizations]
            return false unless installs.is_a?(Array) && installs.length == 1

            bot = installs.first
            bot.is_a?(Hash) && bot[:is_bot] == true && bot[:team_id] == team &&
              identifier?(bot[:user_id], MEMBER) && bot[:user_id] != event[:user]
          end

          def message_keys?(event)
            identifier?(event[:channel], /\AD[A-Z0-9]{1,63}\z/) && identifier?(event[:ts], TIMESTAMP) &&
              (event[:thread_ts].nil? || identifier?(event[:thread_ts], TIMESTAMP))
          end

          def identifier?(value, pattern)
            value.is_a?(String) && value.ascii_only? && pattern.match?(value)
          end

          def original_text?(event)
            text = event[:text]
            return false unless text.is_a?(String) && text.valid_encoding? && !text.strip.empty?

            policy = Legion::Settings[:extensions][:agentic][:language][:partner]
            return false if text.bytesize > policy[:max_input_bytes]
            return false if text.match?(QUOTATION) || text.include?('<@')
            return true unless event.key?(:blocks)

            # Accept Slack's plain rich-text representation only when its
            # visible words match the text field. A quote is a different block.
            section = only_element(event[:blocks], 'rich_text')
            parts = only_element(section, 'rich_text_section')
            return false unless parts&.all? { |part| plain_part?(part) }

            parts.map { |part| part[:text] }.join == text
          end

          def only_element(items, type)
            return unless items.is_a?(Array) && items.length == 1

            item = items.first
            item[:elements] if item.is_a?(Hash) && item[:type] == type && item[:elements].is_a?(Array)
          end

          def plain_part?(part)
            part.is_a?(Hash) && part[:type] == 'text' && part[:text].is_a?(String) && !part.key?(:style)
          end
        end
      end
    end
  end
end
