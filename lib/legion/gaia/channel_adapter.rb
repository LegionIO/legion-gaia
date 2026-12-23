# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/intent_classifier'

module Legion
  module Gaia
    class ChannelAdapter
      include Legion::Logging::Helper

      attr_reader :channel_id, :capabilities

      @adapter_classes = []

      class << self
        attr_reader :adapter_classes

        def register_adapter(klass)
          @adapter_classes << klass unless @adapter_classes.include?(klass)
        end

        def inherited(subclass)
          super
          register_adapter(subclass)
        end

        # A positional plugin can accept optional metadata through **. That
        # does not mean its frame may be passed as a keyword. Decide before
        # invoking the plugin so a delivery error is never retried.
        def keyword_argument?(callable:, name:, **)
          parameters = callable.parameters
          return true if parameters.any? { |type, key| %i[key keyreq].include?(type) && key == name }
          return false if parameters.any? { |type, _| %i[req opt].include?(type) }

          parameters.any? { |type, _| type == :keyrest }
        end
      end

      def initialize(channel_id:, capabilities: [])
        @channel_id = channel_id
        @capabilities = capabilities
        @started = false
      end

      def self.from_settings(_settings = nil, **)
        nil
      end

      def start
        @started = true
      end

      def stop
        @started = false
      end

      def started?
        @started
      end

      def translate_inbound(input = nil, raw_input: input, **)
        raise NotImplementedError, "#{self.class}#translate_inbound must be implemented"
      end

      def translate_outbound(frame = nil, output_frame: frame, **)
        raise NotImplementedError, "#{self.class}#translate_outbound must be implemented"
      end

      def deliver(rendered = nil, rendered_content: rendered, **)
        raise NotImplementedError, "#{self.class}#deliver must be implemented"
      end

      DIRECT_ADDRESS_PATTERN = /\bgaia\b/i

      def supports?(capability)
        capabilities.include?(capability)
      end

      protected

      def build_intent_metadata(text = nil, content: text, **)
        classification = Legion::Gaia::IntentClassifier.classify_with_engagement(content: content)
        {
          interaction_intent: classification[:intent],
          direct_engage: classification[:direct_engage],
          direct_address: classification[:direct_engage] || direct_address?(content)
        }
      end

      private

      def direct_address?(content)
        content.to_s.match?(DIRECT_ADDRESS_PATTERN)
      end
    end
  end
end
