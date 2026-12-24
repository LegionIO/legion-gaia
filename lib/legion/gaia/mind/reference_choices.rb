# frozen_string_literal: true

require 'legion/extensions/agentic/memory/partner_knowledge'
require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Validate a pending question against the exact grants. Once answered,
      # remember only the documents declined for this particular need.
      module ReferenceChoices
        include Legion::Logging::Helper

        def rejected_reference?(fact:, candidates:, **)
          candidates.any? && permitted_references(fact:, candidates:).empty?
        end

        private

        def permitted_references(fact:, candidates:, **)
          return candidates if candidates.empty?

          refusal = reference_declines.find { |row| row[:fact_id] == fact[:id] }
          return candidates unless refusal
          return [] unless refusal[:sources]

          candidates.reject do |candidate|
            refusal[:sources].include?(reference_key(fact_id: fact[:id], candidate:))
          end
        end

        # A refreshed grant or a different passage in the same document
        # cannot overturn a refusal. New content has a different document ID.
        def reference_key(fact_id:, candidate:, **)
          @store.digest(parts: [@scope, fact_id, candidate.fetch(:document_id)])
        end

        def reference_declines
          rows = @context.fetch(:reference_declines, [])
          choice = @context[:reference_choice]
          return rows unless choice && choice[:use_reference] == false
          return rows if rows.any? { |row| row[:fact_id] == choice[:fact_id] }

          # Older snapshots kept only the combined digest. Do not guess
          # which surviving files were declined. Limit this hold to one need.
          rows + [choice.slice(:fact_id)]
        end

        def record_reference_choice!(question:, accepted:, candidates:, **)
          fact_id = question.fetch(:fact_id)
          ids = knowledge.values_at(:facts, :hypotheses).flatten.map { |row| row[:id] }
          rows = reference_declines.select { |row| ids.include?(row[:fact_id]) }
          remember_decline!(rows:, fact_id:, candidates:) unless accepted
          @context[:reference_declines] = rows unless rows.empty?
          @context.delete(:reference_declines) if rows.empty?
          @context[:reference_choice] = question.slice(:fact_id, :support_key).merge(use_reference: accepted)
          log.debug { "[gaia] action=reference_choice accepted=#{accepted} matches=#{candidates.size}" }
        end

        # A later yes applies only to eligible matches in that question.
        # A later no adds to the existing refusals for this need.
        def remember_decline!(rows:, fact_id:, candidates:, **)
          earlier = rows.find { |row| row[:fact_id] == fact_id }
          return if earlier && !earlier[:sources]

          keys = candidates.map { |candidate| reference_key(fact_id:, candidate:) }
          sources = Array(earlier&.fetch(:sources)) | keys
          record = { fact_id: fact_id }
          if sources.size <= Legion::Gaia::Settings::MIND_RECORD_LIMIT
            record[:sources] = sources.sort
          else
            # Retire reference review for this need instead of evicting a refusal.
            log.warn('[gaia] action=reference_choice status=withheld reason=decline_capacity')
          end
          rows.delete(earlier) if earlier
          rows << record
        end

        def clear_reference_choice!(fact_id:, **)
          @context.delete(:reference_choice) if @context.dig(:reference_choice, :fact_id) == fact_id
          @context[:reference_declines]&.reject! { |row| row[:fact_id] == fact_id }
          @context.delete(:reference_declines) if @context[:reference_declines] && @context[:reference_declines].empty?
        end

        def valid_declines?
          rows = @context.fetch(:reference_declines, [])
          limit = Legion::Extensions::Agentic::Memory::PartnerKnowledge::MAX_ENTRIES
          return false unless rows.is_a?(Array) && rows.size <= limit
          return false unless rows.all? { |row| valid_decline?(row:) }

          rows.uniq { |row| row[:fact_id] }.size == rows.size
        end

        def valid_decline?(row:, **)
          return false unless row.is_a?(Hash) && digest?(row[:fact_id])
          return true if row.size == 1

          keys = row[:sources]
          return false unless row.size == 2 && keys.is_a?(Array)
          return false unless keys.size.between?(1, Legion::Gaia::Settings::MIND_RECORD_LIMIT)

          keys.uniq.size == keys.size && keys.all? { |key| digest?(key) }
        end
      end
    end
  end
end
