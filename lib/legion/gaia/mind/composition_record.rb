# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Keep the native typed result as data. Active Manifest and evidence
      # checks belong to the later consumer, never this preserving codec.
      module CompositionRecord
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        SUGGESTION = %i[schema_version definition source_vector evidence_refs counterexample origination].freeze

        def self.valid?(record:, **)
          fields = Legion::Gaia::Mind::QuestionBindings
          return false unless fields.fields?(record:, required: %i[success suggestions count reason])
          return false unless [true, false].include?(record[:success]) && record[:suggestions].is_a?(Array)
          return false unless record[:count].is_a?(Integer) && record[:count] == record[:suggestions].size
          return false unless plain?(value: record) && Legion::JSON.dump(record).bytesize <= 131_072

          record[:suggestions].all? { |row| suggestion?(record: row) }
        end

        def self.suggestion?(record:, **)
          fields = Legion::Gaia::Mind::QuestionBindings
          return false unless fields.fields?(record:, required: SUGGESTION) && record[:schema_version].eql?(1)
          return false unless record[:definition].is_a?(Hash) && vector?(rows: record[:source_vector])
          unless references?(rows: record[:evidence_refs]) && counterexample?(record: record[:counterexample])
            return false
          end
          return false unless origination?(record: record[:origination])

          definition_bounds?(definition: record[:definition])
        end

        def self.vector?(rows:, **)
          fields = Legion::Gaia::Mind::QuestionBindings
          return false unless rows.is_a?(Array) && rows.size == 2
          return false unless rows.all? do |row|
            fields.fields?(record: row, required: %i[subject_key source_digest]) &&
            row.values.all? { |value| fields.digest?(value:) }
          end

          keys = rows.map { |row| row[:subject_key] }
          keys.uniq == keys && keys.sort == keys
        end

        def self.references?(rows:, **)
          rows.is_a?(Array) && rows.size <= 256 && rows.all? { |row| reference?(record: row) }
        end

        def self.reference?(record:, **)
          fields = Legion::Gaia::Mind::QuestionBindings
          fields.fields?(record:, required: %i[reference sha256]) &&
            fields.opaque?(value: record[:reference], limit: 131_072) && fields.digest?(value: record[:sha256])
        end

        def self.counterexample?(record:, **)
          fields = Legion::Gaia::Mind::QuestionBindings
          fields.fields?(record:, required: %i[source_ref changed_dimension expected proof_refs]) &&
            reference?(record: record[:source_ref]) && fields.opaque?(value: record[:changed_dimension],
                                                                      limit: 131_072) &&
            record[:expected] == 'incompatible' && references?(rows: record[:proof_refs])
        end

        def self.origination?(record:, **)
          fields = Legion::Gaia::Mind::QuestionBindings
          fields.fields?(record:,
                         required: %i[kind inventory_revision evidence_refs pairing_supplied
                                      mapping_supplied]) &&
            record[:kind] == 'deterministic_contract_join' &&
            fields.opaque?(value: record[:inventory_revision],
                           limit: 131_072) && references?(rows: record[:evidence_refs]) &&
            [record[:pairing_supplied], record[:mapping_supplied]].all? { |value| [true, false].include?(value) }
        end

        def self.definition_bounds?(definition:, **)
          { operations: 256, members: 8, relationships: 16 }.all? do |key, maximum|
            !definition.key?(key) || (definition[key].is_a?(Array) && definition[key].size <= maximum)
          end
        end

        def self.plain?(value:, depth: 0, **)
          return false if depth > 12

          case value
          when Hash
            keys = value.keys
            keys.all? { |key| (key.is_a?(String) || key.is_a?(Symbol)) && text?(value: key.to_s) } &&
              keys.map(&:to_s).uniq.size == keys.size && value.values.all? do |item|
                                                           plain?(value: item, depth: depth + 1)
                                                         end
          when Array then value.all? { |item| plain?(value: item, depth: depth + 1) }
          when String then text?(value:)
          when Integer, TrueClass, FalseClass, NilClass then true
          when Float then value.finite?
          else false
          end
        end

        def self.text?(value:, **)
          value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?)
        end
      end
    end
  end
end
