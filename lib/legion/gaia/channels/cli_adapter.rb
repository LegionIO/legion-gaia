# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/channel_adapter'
require 'legion/gaia/input_frame'

module Legion
  module Gaia
    module Channels
      class CliAdapter < Legion::Gaia::ChannelAdapter
        include Legion::Logging::Helper

        CAPABILITIES = %i[rich_text inline_code file_attachment syntax_highlighting].freeze

        def self.from_settings(options = nil, settings: options, **)
          return nil unless settings[:channels][:cli][:enabled]

          new
        end

        def initialize
          super(channel_id: :cli, capabilities: CAPABILITIES)
          @output_buffer = []
          @mutex = Mutex.new
        end

        def translate_inbound(input = nil, raw_input: input, auth_context: {}, principal_id: nil,
                              session_continuity_id: nil, metadata: {}, **)
          text = raw_input.is_a?(String) ? raw_input : raw_input.to_s

          Legion::Gaia::InputFrame.new(
            content: text,
            channel_id: :cli,
            content_type: :text,
            channel_capabilities: CAPABILITIES,
            device_context: { platform: :desktop, input_method: :keyboard },
            auth_context: auth_context,
            principal_id: principal_id,
            session_continuity_id: session_continuity_id,
            metadata: metadata.merge(source_type: :human_direct, salience: 0.9, direct_address: direct_address?(text))
          )
        end

        def translate_outbound(frame = nil, output_frame: frame, **)
          output_frame.content.to_s
        end

        def deliver(rendered = nil, rendered_content: rendered, **)
          @mutex.synchronize { @output_buffer << rendered_content }
          rendered_content
        end

        def drain_output
          @mutex.synchronize do
            output = @output_buffer.dup
            @output_buffer.clear
            output
          end
        end

        def last_output
          @mutex.synchronize { @output_buffer.last }
        end

        def output_buffer_size
          @mutex.synchronize { @output_buffer.size }
        end
      end
    end
  end
end
