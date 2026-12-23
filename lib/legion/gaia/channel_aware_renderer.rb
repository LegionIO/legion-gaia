# frozen_string_literal: true

require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class ChannelAwareRenderer
      include Legion::Logging::Helper

      def initialize(settings: {}, **)
        # Only explicit constructor options belong to this renderer. Resolve
        # everything else from the active profile when the frame is delivered.
        @overrides = settings.fetch(:output, {}).dup.freeze
      end

      def render(frame = nil, output_frame: frame, **)
        key = length_key(output_frame)
        return output_frame unless key

        output = Legion::Settings[:gaia][:output]
        max_length = @overrides.fetch(key, output.fetch(key))
        content = output_frame.content.to_s
        return output_frame if content.length <= max_length

        mobile_max = @overrides.fetch(:mobile_max_length, output[:mobile_max_length])
        suggest = @overrides.fetch(:suggest_channel_switch, output[:suggest_channel_switch])
        suggestion = transition_suggestion(output_frame) if suggest && content.length > mobile_max
        truncate_frame(output_frame, content, max_length, suggestion)
      end

      private

      def truncate_frame(output_frame, content, max_length, suggestion)
        suggestion = nil if suggestion && suggestion.length + 2 >= max_length
        suffix = suggestion ? "\n\n#{suggestion}" : ''
        truncated_content = content[0, max_length - suffix.length] + suffix

        hints = output_frame.channel_hints.merge(
          truncated: true, original_length: content.length,
          suggest_channel_switch: !suggestion.nil?, transition_suggestion: suggestion
        )

        Legion::Gaia::OutputFrame.new(
          content: truncated_content, channel_id: output_frame.channel_id,
          id: output_frame.id, in_reply_to: output_frame.in_reply_to,
          content_type: output_frame.content_type,
          session_continuity_id: output_frame.session_continuity_id,
          channel_hints: hints, metadata: output_frame.metadata,
          created_at: output_frame.created_at
        )
      end

      def length_key(frame)
        case frame.channel_id
        when :teams
          case frame.metadata[:device_context]
          when :mobile then :mobile_max_length
          when :desktop then :teams_desktop_max_length
          end
        when :teams_mobile then :mobile_max_length
        when :teams_desktop then :teams_desktop_max_length
        when :slack then :slack_max_length
        when :voice then :voice_max_length
        end
      end

      def transition_suggestion(output_frame)
        richer = richer_channel(output_frame.channel_id)
        return nil unless richer

        "(Full response available on #{richer} - content was truncated for this channel)"
      end

      def richer_channel(current)
        richness = { voice: :slack, slack: :cli, teams: :cli }
        richness[current]
      end
    end
  end
end
