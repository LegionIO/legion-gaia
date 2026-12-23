# frozen_string_literal: true

require 'timeout'
require 'socket'
require 'legion/logging/helper'
require 'legion/gaia/channel_adapter'
require 'legion/gaia/input_frame'
require 'legion/gaia/channels/teams/bot_framework_auth'
require 'legion/gaia/channels/teams/conversation_store'
require 'legion/gaia/channels/teams/webhook_handler'

module Legion
  module Gaia
    module Channels
      class TeamsAdapter < Legion::Gaia::ChannelAdapter
        include Legion::Logging::Helper

        CAPABILITIES = %i[rich_text adaptive_cards proactive_messaging mobile desktop mentions].freeze
        MOBILE_CAPABILITIES = %i[rich_text adaptive_cards mobile mentions].freeze
        DESKTOP_CAPABILITIES = %i[rich_text adaptive_cards desktop mentions file_attachment].freeze

        attr_reader :conversation_store, :app_id, :last_presence_status

        def self.from_settings(options = nil, settings: options, **)
          channel = settings[:channels][:teams]
          return nil unless channel[:enabled]

          new(
            app_id: channel[:app_id],
            default_conversation_id: channel[:default_conversation_id]
          )
        end

        def initialize(app_id: nil, default_conversation_id: nil, **)
          super(channel_id: :teams, capabilities: CAPABILITIES)
          @app_id = app_id
          @default_conversation_id = default_conversation_id
          @conversation_store = Legion::Gaia::Channels::Teams::ConversationStore.new
          @last_presence_status = nil
        end

        def update_presence_status(status)
          @last_presence_status = status
          log.info("TeamsAdapter presence updated status=#{status}")
        end

        def translate_inbound(input = nil, raw_input: input, auth_context: {}, **)
          return nil unless raw_input.is_a?(Hash)

          activity = raw_input

          identity = Legion::Gaia::Channels::Teams::BotFrameworkAuth.extract_identity(activity: activity)
          return unless identity

          conversation = activity['conversation'] || activity[:conversation] || {}
          conversation_id = conversation['id'] || conversation[:id]
          activity_id = activity['id'] || activity[:id]
          reply = activity.fetch('replyToId') { activity[:replyToId] }
          return unless reply.nil? || valid_reply?(reference: reply, activity_id: activity_id, room: conversation_id)

          text = activity['text'] || activity[:text] || ''
          text = strip_mention(text, activity)

          conversation_store.store_from_activity(activity: activity)
          log.debug("TeamsAdapter translated inbound activity_id=#{activity_id}")

          Legion::Gaia::InputFrame.new(
            content: text.strip,
            channel_id: :teams,
            content_type: detect_content_type(activity),
            channel_capabilities: capabilities_for_device(activity),
            device_context: build_device_context(activity),
            auth_context: build_auth_context(identity, activity).merge(auth_context),
            metadata: {
              source_type: :human_direct,
              salience: 0.9,
              **build_intent_metadata(content: text.strip),
              conversation_id: conversation_id,
              tenant_id: identity[:tenant_id],
              activity_id: activity_id,
              exchange_id: activity_id,
              **(reply ? { in_reply_to: reply } : {}),
              activity_type: activity['type'] || activity[:type]
            }
          )
        end

        def translate_outbound(frame = nil, output_frame: frame, **)
          content = output_frame.content.to_s
          if output_frame.content_type == :adaptive_card
            { type: 'adaptive_card', card: output_frame.content }
          else
            { type: 'text', text: content }
          end
        end

        def deliver(rendered = nil, rendered_content: rendered, conversation_id: nil, tenant_id: nil,
                    expected_reference: nil, **)
          resolved_id = conversation_id || @default_conversation_id
          ref = resolved_id && conversation_store.conversation(conversation_id: resolved_id, tenant_id: tenant_id)
          if expected_reference && !same_destination?(reference: expected_reference, current: ref)
            return { delivered: false, reason: :binding_changed }
          end

          unless ref
            log.error('TeamsAdapter deliver failed error=no_conversation_reference')
            return { error: :no_conversation_reference }
          end

          log.info('TeamsAdapter delivering')
          deliver_via_bot(rendered_content, ref)
        end

        # A newer activity can refresh the same personal conversation while
        # a worker is preparing its answer. Only the destination must match.
        def same_destination?(reference:, current:, **)
          return false unless current && reference

          current.to_h.except(:updated_at, :last_activity_id) == reference.to_h.except(:updated_at, :last_activity_id)
        end

        def deliver_proactive(frame = nil, output_frame: frame, **)
          user_id = output_frame.metadata[:target_user]
          return { error: :no_target_user } unless user_id

          tenant_id = output_frame.metadata[:tenant_id] || conversation_store.user_profile(user_id: user_id)&.tenant_id
          conversation_id = resolve_proactive_conversation(user_id: user_id, tenant_id: tenant_id)
          return conversation_id if conversation_id.is_a?(Hash) && conversation_id[:error]

          rendered = translate_outbound(output_frame: output_frame)
          log.info('TeamsAdapter proactive delivery')
          deliver(rendered_content: rendered, conversation_id: conversation_id, tenant_id: tenant_id)
        end

        def create_proactive_conversation(user_id:, tenant_id: nil, **)
          profile = conversation_store.user_profile(user_id: user_id, tenant_id: tenant_id)
          service_url = profile&.service_url
          resolved_tenant = tenant_id || profile&.tenant_id
          return { error: :no_service_url } unless service_url
          return { error: :no_target_tenant } if resolved_tenant.to_s.empty?
          return { error: :bot_runner_not_available } unless bot_runner_available?

          bot = Legion::Extensions::MicrosoftTeams::Client.new
          result = bot.create_conversation(
            service_url: service_url,
            bot_id: app_id,
            user_id: user_id,
            tenant_id: resolved_tenant
          )
          return result if result.is_a?(Hash) && result[:error]

          conversation_id = result[:conversation_id] || result['id']
          conversation_store.store(
            conversation_id: conversation_id,
            service_url: service_url,
            tenant_id: resolved_tenant,
            user_id: user_id,
            conversation_type: 'personal'
          )
          log.info('TeamsAdapter created proactive conversation')
          conversation_id
        rescue IOError, SystemCallError, Timeout::Error, SocketError => e
          handle_exception(e, level: :warn, operation: 'gaia.channels.teams_adapter.create_proactive_conversation')
          { error: :create_conversation_failed, message: 'Teams conversation unavailable' }
        end

        def validate_inbound(bearer = nil, token: bearer, allow_emulator: false, **)
          return { valid: false, error: :no_app_id } if app_id.to_s.strip.empty?

          Legion::Gaia::Channels::Teams::BotFrameworkAuth.validate_token(
            token: token, app_id: app_id, allow_emulator: allow_emulator
          )
        end

        private

        def valid_reply?(reference:, activity_id:, room:)
          return false if reference == activity_id

          [reference, activity_id, room].all? do |id|
            id.is_a?(String) && id.bytesize.between?(1, 256) && id.valid_encoding? &&
              id.strip == id && !id.match?(/[[:cntrl:]]/)
          end
        end

        def strip_mention(text, activity)
          recipient = activity['recipient'] || activity[:recipient] || {}
          bot_id = recipient['id'] || recipient[:id]
          entities = activity['entities'] || activity[:entities] || []
          entities.select { |e| mention_for_bot?(e, bot_id) }.each do |entity|
            text = text.gsub(entity['text'] || entity[:text] || '', '')
          end
          text
        end

        def mention_for_bot?(entity, bot_id)
          return false unless (entity['type'] || entity[:type]) == 'mention'

          (entity.dig('mentioned', 'id') || entity.dig(:mentioned, :id)) == bot_id
        end

        def detect_content_type(activity)
          attachments = activity['attachments'] || activity[:attachments] || []
          return :adaptive_card if attachments.any? { |a| (a['contentType'] || a[:contentType])&.include?('adaptive') }
          return :file if attachments.any? { |a| (a['contentType'] || a[:contentType])&.include?('file') }

          :text
        end

        def capabilities_for_device(activity)
          channel_data = activity['channelData'] || activity[:channelData] || {}
          client_info = channel_data['clientInfo'] || channel_data[:clientInfo] || {}
          platform = client_info['platform'] || client_info[:platform]

          case platform&.downcase
          when 'ios', 'android' then MOBILE_CAPABILITIES
          else DESKTOP_CAPABILITIES
          end
        end

        def build_device_context(activity)
          channel_data = activity['channelData'] || activity[:channelData] || {}
          client_info = channel_data['clientInfo'] || channel_data[:clientInfo] || {}
          platform = client_info['platform'] || client_info[:platform]

          {
            platform: platform&.downcase&.to_sym || :desktop,
            input_method: :keyboard,
            locale: client_info['locale'] || client_info[:locale]
          }
        end

        def build_auth_context(identity, activity)
          {
            aad_object_id: identity[:aad_object_id],
            user_id: identity[:user_id],
            user_name: identity[:user_name],
            tenant_id: identity[:tenant_id],
            service_url: activity['serviceUrl'] || activity[:serviceUrl]
          }
        end

        def deliver_via_bot(rendered_content, ref)
          unless bot_runner_available?
            log.error('TeamsAdapter deliver_via_bot failed error=bot_runner_not_available')
            return { error: :bot_runner_not_available,
                     message: 'lex-microsoft_teams Bot runner not loaded' }
          end

          bot = Legion::Extensions::MicrosoftTeams::Client.new
          if rendered_content.is_a?(Hash) && rendered_content[:type] == 'adaptive_card'
            log.info('TeamsAdapter sending adaptive card')
            bot.send_card(service_url: ref.service_url, conversation_id: ref.conversation_id,
                          card: rendered_content[:card])
          else
            text = rendered_content.is_a?(Hash) ? rendered_content[:text] : rendered_content.to_s
            log.info('TeamsAdapter sending text')
            bot.send_text(service_url: ref.service_url, conversation_id: ref.conversation_id,
                          text: text)
          end
        end

        # Outbound delivery requires the optional lex-microsoft_teams plugin.
        def bot_runner_available?
          defined?(Legion::Extensions::MicrosoftTeams::Client)
        end

        def resolve_proactive_conversation(user_id:, tenant_id: nil)
          existing = conversation_store.conversations_for_user(user_id: user_id, tenant_id: tenant_id)
          unless existing.empty?
            log.debug('TeamsAdapter reused proactive conversation')
            return existing.first.conversation_id
          end

          create_proactive_conversation(user_id: user_id, tenant_id: tenant_id)
        end
      end
    end
  end
end
