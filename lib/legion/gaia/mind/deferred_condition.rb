# frozen_string_literal: true

require 'legion/extensions/agentic/language/partner_insights'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Language owns the independent verdict. Keep only the selected change
      # and its prior, in the worker that received the verdict.
      class DeferredCondition
        include Legion::Logging::Helper

        def self.reviewed(view:, review:, proof:, turn:, **)
          return {} unless view[:status] == :queued && proof&.dig(:success)
          return {} unless turn[:concepts]&.one?

          item = turn[:concepts].first
          return {} unless item.values_at(:kind, :action, :source) == %w[need correct explicit]
          return {} unless (item.keys - Legion::Extensions::Agentic::Language::PartnerInsights::CONCEPT_FIELDS).empty?

          candidates = review.dig(:input, :candidates)
          return {} unless candidates&.one?

          chosen = candidates.first
          return {} unless chosen.values_at(:group, :purpose) == %w[concepts standing_condition]
          return {} unless chosen[:proposal] == item.slice(:kind, :action, :scope, :topic, :value, :source)
          return {} unless cited_subject?(topic: item[:topic], evidence: chosen[:evidence])

          { condition: new(item:, prior: chosen[:prior]) }
        end

        # A shared unit and a partial topic match cannot switch the subject.
        def self.cited_subject?(topic:, evidence:, **)
          language = Legion::Extensions::Agentic::Language::PartnerInsights::Grounding
          subject = topic.unicode_normalize(:nfkc).downcase(:fold)
          quote = evidence.unicode_normalize(:nfkc).downcase(:fold)
          return quote.include?(subject) if subject.match?(language::COMPACT_SCRIPT)

          names = subject.scan(language::TERMS)
          names.any? && (names - quote.scan(language::TERMS)).empty?
        end
        private_class_method :cited_subject?

        def initialize(item:, prior:)
          @change = ::Ractor.make_shareable(item, copy: true)
          @prior = ::Ractor.make_shareable(prior, copy: true)
        end
        private_class_method :new

        def active?(profile:, key:, turn:, **)
          return false unless turn[:concepts] == [@change] && key[:preferences] == [] && key[:signals] == []
          return false unless key[:revision] == profile.partnership.revision(conversation: key[:conversation])

          current = profile.partnership.standing_facts.find { |row| row[:id] == @change[:ref] }
          return false unless current && current[:source] == 'explicit'
          return false unless @prior == current.slice(:kind, :topic, :scope, :value)
          return false unless current.slice(:kind, :topic, :scope) == @change.slice(:kind, :topic, :scope)
          return false if current.values_at(:deliverable_requirement, :evidence_requirement, :review_requirement).any?

          same_measure?(previous: current[:value], revised: @change[:value])
        end

        private

        # Compare the approved labels, never parse the person's wording again.
        # Preserve units, signs and every other qualifier in the active value.
        def same_measure?(previous:, revised:)
          language = Legion::Extensions::Agentic::Language::PartnerInsights::Grounding
          parts = previous.split(language::QUANTITY, -1)
          return false unless parts == revised.split(language::QUANTITY, -1)

          old = previous.scan(language::QUANTITY)
          updated = revised.scan(language::QUANTITY)
          changes = old.each_index.reject { |i| old[i] == updated[i] }
          return false unless changes.one?

          index = changes.first
          left, right = parts.slice(index, 2)
          return false if left[-1]&.match?(language::TERMS) && !left[-1].match?(language::COMPACT_SCRIPT)
          return false if index.positive? && left.empty?

          units = old[index].gsub(language::TERMS, '')
          return false unless units == updated[index].gsub(language::TERMS, '')
          return false if right.empty? && units.empty?

          magnitude(old[index]) != magnitude(updated[index])
        end

        def magnitude(amount)
          digits = amount.scan(Legion::Extensions::Agentic::Language::PartnerInsights::Grounding::TERMS)
          Rational(digits.join('.'), exception: false) || digits
        end
      end
    end
  end
end
