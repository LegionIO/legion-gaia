# frozen_string_literal: true

require 'legion/gaia/mind/inquiry_record'
require 'legion/gaia/mind/future_records'
require 'legion/gaia/mind/composition_record'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Original opaque references are preserved without lookup or dispatch.
      module QuestionBindings
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        REQUEST = %i[project_ref request_ref request_revision request_digest goal_id goal_revision purpose_revision
                     implementation input_digest].freeze
        REQUEST_OPTIONAL = %i[invocation_ref native_idempotency_key native_task_id entry_binding result_ref
                              result_digest].freeze
        ENTRY = %i[chain_id chain_name root_function_id scope_kind scope_ref tenant_id request_revision request_digest
                   graph_revision].freeze

        def self.valid?(row:, **)
          (!row.key?(:inquiry) || Legion::Gaia::Mind::InquiryRecord.valid?(record: row[:inquiry],
                                                                           question: row[:question])) &&
            (!row.key?(:request) || request?(record: row[:request])) &&
            (!row.key?(:offer) || offer?(record: row[:offer])) &&
            (!row.key?(:composition) || Legion::Gaia::Mind::CompositionRecord.valid?(record: row[:composition]))
        end

        def self.request?(record:, **)
          return false unless fields?(record:, required: REQUEST, optional: REQUEST_OPTIONAL)
          return false unless record.values_at(:project_ref, :request_ref).all? { |value| opaque?(value:, limit: 256) }
          return false unless record.values_at(:request_revision, :goal_revision).all? { |value| positive?(value:) }
          return false unless record.values_at(:request_digest, :goal_id, :purpose_revision, :implementation,
                                               :input_digest).all? { |value| digest?(value:) }

          request_options?(record:)
        end

        def self.request_options?(record:, **)
          if record.key?(:invocation_ref)
            value = record[:invocation_ref]
            return false unless positive?(value:) || opaque?(value:, limit: 256)
          end
          return false if record.key?(:native_idempotency_key) && !digest?(value: record[:native_idempotency_key])

          if record.key?(:native_task_id)
            valid_task = record.key?(:native_idempotency_key) && positive?(value: record[:native_task_id])
            return false unless valid_task
          end
          return false if record.key?(:entry_binding) && !entry?(record: record[:entry_binding], request: record)
          return false unless record.key?(:result_ref) == record.key?(:result_digest)

          !record.key?(:result_ref) || (opaque?(value: record[:result_ref],
                                                limit: 256) && digest?(value: record[:result_digest]))
        end

        def self.entry?(record:, request:, **)
          return false unless fields?(record:, required: ENTRY)
          return false unless record.values_at(:chain_id, :root_function_id).all? { |value| positive?(value:) }
          return false unless record.values_at(:chain_name, :scope_kind).all? { |value| opaque?(value:, limit: 512) }
          return false unless record.values_at(:scope_ref, :tenant_id).all? { |value| native_identity?(value:) }
          return false unless digest?(value: record[:graph_revision])

          record[:request_revision] == request[:request_revision] && record[:request_digest] == request[:request_digest]
        end

        def self.offer?(record:, **)
          return false unless fields?(record:, required: %i[provider_key source catalog_revision])
          return false unless provider?(value: record[:provider_key]) && digest?(value: record[:catalog_revision])

          source = record[:source]
          return false unless fields?(record: source, required: %i[gem version revision digest])
          return false unless source.values_at(:gem, :version).all? { |value| opaque?(value:, limit: 128) }
          return false unless source[:revision].nil? || opaque?(value: source[:revision], limit: 320)

          digest?(value: source[:digest])
        end

        def self.fields?(record:, required:, optional: [], **)
          record.is_a?(Hash) && (required - record.keys).empty? && (record.keys - required - optional).empty?
        end

        def self.positive?(value:, **)
          value.is_a?(Integer) && value.between?(1, (2**63) - 1)
        end

        def self.native_identity?(value:, **)
          (value.is_a?(Integer) && value.between?(0, (2**63) - 1)) || opaque?(value:, limit: 512)
        end

        def self.provider?(value:, **)
          value.is_a?(String) && value.ascii_only? && value.match?(/\A[A-Za-z0-9_.:-]{1,128}\z/)
        end

        def self.opaque?(value:, limit:, **)
          Legion::Gaia::Mind::InquiryRecord.opaque?(value:, limit:)
        end

        def self.digest?(value:, **)
          Legion::Gaia::Mind::FutureRecords.digest?(value:)
        end
      end
    end
  end
end
