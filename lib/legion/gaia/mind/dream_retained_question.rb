# frozen_string_literal: true

require 'legion/gaia/mind/retained_question'

module Legion
  module Gaia
    class Mind
      # Bind an accepted private Dream to one current retained question without
      # copying question text or source payload into the persisted review entry.
      module DreamRetainedQuestion
        UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
        DIGEST = /\A[0-9a-f]{64}\z/

        module_function

        def binding(source_occurrences:, **)
          origin = Array(source_occurrences).filter_map do |row|
            next unless row.is_a?(Hash) && row[:field] == :questions && row[:origins].is_a?(Array)

            row[:origins].find { |item| item.is_a?(Hash) && item[:kind] == 'wonder' }
          end.first
          return unless origin

          source = origin[:source]
          revision = origin[:revision]
          return unless source?(source: source) && digest?(value: revision)

          { source: copy_source(source: source), id: source[:wonder_id].dup.freeze,
            revision: revision.dup.freeze }.freeze
        end

        def receipt(binding:, **)
          return unless binding.is_a?(Hash) && binding.keys.sort == %i[id revision source]
          return unless source?(source: binding[:source]) && binding[:id] == binding[:source][:wonder_id]
          return unless digest?(value: binding[:revision])

          { id: binding[:id].dup.freeze, revision: binding[:revision].dup.freeze }.freeze
        end

        def receipt?(value:, **)
          return false unless value.is_a?(Hash) && value.keys.sort == %i[id revision]
          return false unless UUID.match?(value[:id])

          digest?(value: value[:revision])
        end

        def source?(source:, **)
          Legion::Gaia::Mind::RetainedQuestion.source?(source: source) && UUID.match?(source[:wonder_id])
        end

        def digest?(value:, **)
          value.is_a?(String) && value.ascii_only? && DIGEST.match?(value)
        end

        def copy_source(source:)
          source.to_h do |key, value|
            copy = value.is_a?(Array) ? value.map(&:dup).freeze : value.dup.freeze
            [key, copy]
          end.freeze
        end
        private_class_method :copy_source
      end
    end
  end
end
