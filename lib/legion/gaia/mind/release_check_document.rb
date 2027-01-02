# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Release documents select one exact grammar before any prediction or
      # observation reader can use them. Version two stays inert until its
      # separate consumption and assessment path is available.
      module ReleaseCheckDocument
        include Legion::Logging::Helper

        private

        def checked_document(text:, focus:, **)
          document = Legion::JSON.load(text)
          return version_two_document(document: document, focus: focus) if document.is_a?(Hash) && document.key?(:v)

          legacy_document(document: document, focus: focus)
        rescue Legion::JSON::ParseError => e
          # ParseError retains the complete input and parser cause. Neither may
          # cross the async logging boundary, even if the sink redacts messages.
          failure = e.class.new('Invalid release check document').tap { |error| error.set_backtrace(e.backtrace) }
          handle_exception(failure, level: :warn, operation: 'gaia.release_check.read')
          nil
        end

        def version_two_document(document:, focus:, **)
          return unless document[:v] == 2

          inputs = release_checker.prediction_inputs(document: document, focus: focus)
          return if inputs.empty?

          { version: 2, document: document, prediction_inputs: inputs }.freeze
        end

        def legacy_document(document:, focus:, **)
          return unless release_checker.valid?(document: document, focus: focus)

          { version: 1, document: document }.freeze
        end

        def release_checker
          Legion::Extensions::Agentic::Executive::GoalManagement::ReleaseCheck
        end
      end
    end
  end
end
