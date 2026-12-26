# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'
require 'legion/gaia/channel_adapter'
require 'legion/gaia/routes'

module Legion
  module Gaia
    module Channels
      module Teams
        class WebhookHandler
          include Legion::Logging::Helper

          attr_reader :adapter

          def initialize(adapter:, **)
            @adapter = adapter
          end

          def handle(request_body:, auth_header: nil, **)
            activity = parse_activity(request_body)
            return error_response(:invalid_payload, 'Could not parse activity') unless activity

            return error_response(:auth_failed, :no_app_id) if adapter.app_id.to_s.strip.empty?
            return error_response(:missing_auth, 'Authorization header is required') if auth_header.to_s.empty?

            token = extract_bearer_token(auth_header)
            return error_response(:auth_failed, :invalid_bearer) unless token

            verify = adapter.method(:validate_inbound)
            validation = if Legion::Gaia::ChannelAdapter.keyword_argument?(callable: verify, name: :token)
                           verify.call(token: token)
                         else
                           verify.call(token)
                         end
            return error_response(:auth_failed, :invalid_token) unless validation[:valid] == true

            activity_type = activity['type'] || activity[:type]
            return handle_message(activity) if activity_type == 'message'

            store = adapter.conversation_store.method(:store_from_activity)
            if Legion::Gaia::ChannelAdapter.keyword_argument?(callable: store, name: :activity)
              store.call(activity: activity)
            else
              store.call(activity)
            end
            case activity_type
            when 'conversationUpdate' then handle_conversation_update(activity)
            when 'invoke' then handle_invoke(activity)
            else handle_other(activity)
            end
          end

          private

          def handle_message(activity)
            translate = adapter.method(:translate_inbound)
            frame = if Legion::Gaia::ChannelAdapter.keyword_argument?(callable: translate, name: :raw_input)
                      translate.call(raw_input: activity)
                    else
                      translate.call(activity)
                    end
            return error_response(:translate_failed, 'Could not translate activity') unless frame

            result = Legion::Gaia.ingest(input_frame: frame)
            receipt = Legion::Gaia::Routes.ingest_receipt(result: result, frame_id: frame.id)
            log.info("Teams message status=#{receipt[:status]}")
            receipt
          end

          def handle_conversation_update(activity)
            members_added = activity['membersAdded'] || activity[:membersAdded] || []
            members_removed = activity['membersRemoved'] || activity[:membersRemoved] || []

            {
              status: 200,
              type: :conversation_update,
              members_added: members_added.size,
              members_removed: members_removed.size
            }
          end

          def handle_invoke(activity)
            { status: 200, type: :invoke, activity_type: activity['name'] || activity[:name] }
          end

          def handle_other(activity)
            { status: 200, type: :ignored, activity_type: activity['type'] || activity[:type] }
          end

          def parse_activity(body)
            return body if body.is_a?(Hash)

            return unless body.is_a?(String)

            activity = Legion::JSON.load(body)
            activity if activity.is_a?(Hash)
          rescue Legion::JSON::ParseError => e
            # ParseError retains the complete input and parser cause. Neither may cross
            # the async logging boundary, even if the sink redacts messages.
            failure = e.class.new('Invalid Teams activity').tap { |error| error.set_backtrace(e.backtrace) }
            handle_exception(failure, level: :warn, operation: 'gaia.channels.teams.webhook_handler.parse_activity')
            nil
          end

          def extract_bearer_token(header)
            return nil unless header.is_a?(String)

            header[/\ABearer[ \t]+(\S+)\z/i, 1]
          end

          def error_response(type, detail)
            status = %i[missing_auth auth_failed].include?(type) ? 401 : 400
            { status: status, type: type, detail: detail }
          end
        end
      end
    end
  end
end
