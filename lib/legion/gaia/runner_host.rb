# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Gaia
    class RunnerHost
      include Legion::Logging::Helper

      attr_accessor :last_tick_result

      attr_reader :runner_module, :identity

      def initialize(extension = nil, runner_module: extension, identity: nil, **)
        @runner_module = runner_module
        @identity = identity
        extend runner_module if runner_module.is_a?(Module) && !runner_module.is_a?(Class)
        log.debug("RunnerHost initialized runner_module=#{runner_module}")
      end

      # Ruby dispatches discovered runner methods through this protocol. Keep
      # the provider's arguments intact, including blocks and keyword payloads.
      def method_missing(method_name, ...)
        return @runner_module.public_send(method_name, ...) if @runner_module.respond_to?(method_name)

        instance = runner_instance
        return instance.public_send(method_name, ...) if instance.respond_to?(method_name)

        super
      end

      def respond_to_missing?(method_name, include_private = false)
        return true if @runner_module.respond_to?(method_name, include_private)
        return true if @runner_module.is_a?(Class) && @runner_module.method_defined?(method_name)

        super
      end

      # Follow the same dispatch order as Ruby and method_missing. A class can
      # offer both a singleton and an instance method with different scopes.
      def runner_method_parameters(method_name:, **)
        return method(method_name).parameters if singleton_class.public_method_defined?(method_name)
        return @runner_module.method(method_name).parameters if @runner_module.respond_to?(method_name)
        return [] unless @runner_module.is_a?(Class) && @runner_module.public_method_defined?(method_name)

        @runner_module.instance_method(method_name).parameters
      end

      def supports_keyword?(method_name:, keyword:, **)
        runner_method_parameters(method_name: method_name).any? do |kind, name|
          %i[key keyreq].include?(kind) && name == keyword
        end
      end

      def to_s
        "RunnerHost(#{@runner_module})"
      end

      def inspect
        "#<#{self.class} module=#{@runner_module}>"
      end

      private

      def runner_instance
        @runner_instance ||= @runner_module.new if @runner_module.is_a?(Class)
      end
    end
  end
end
