# frozen_string_literal: true

require 'digest/sha2'
require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Gaia
    # Lookup bytes use explicit native encodings, never adapter defaults.
    module KeyEncoding
      extend Legion::Logging::Helper

      FORMATS = %i[compact pretty].freeze

      def self.digest(parts:, format: :compact, **)
        bytes = case format
                when :compact then Legion::JSON.generate(parts)
                when :pretty then Legion::JSON.pretty_generate(parts)
                else raise ArgumentError, 'unknown GAIA key encoding'
                end
        Digest::SHA256.hexdigest(bytes)
      end

      def self.digests(parts:, **)
        Legion::Gaia::KeyEncoding::FORMATS.map { |format| digest(parts: parts, format: format) }.uniq
      end
    end
  end
end
