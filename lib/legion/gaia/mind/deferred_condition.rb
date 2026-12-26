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
        extend Legion::Logging::Helper

        # The normalized topic can contain words the person never used. A
        # narrower name is safe only for the original signed statement with
        # exactly one amount changed. Only the scoped marker survives.
        def self.restatement(frame:, prior:, profile:, language:, state:, store:, **)
          return unless direct_input?(frame:)

          count, bytes = language.values_at(:max_recent_messages, :max_recent_bytes)
          return unless count.positive? && frame.content.bytesize <= bytes

          items = prior.reject { |row| row[:kind] == 'goal' }
          return unless items.one? && items.first.values_at(:kind, :source) == %w[need explicit]

          current = items.first
          label = current.fetch(:value)
          earlier, proposed = measures(content: frame.content, label:)
          return unless earlier && earlier.bytesize <= bytes

          source = source_input(current:, profile:, count:)
          return unless source

          thread = source[:conversation]
          anchor = profile.partnership.dialogue_anchor(conversation: thread)
          return unless anchor && anchor[:input_id] == source[:id]

          digest = store.digest(parts: [frame.metadata[:project], earlier])
          return unless [digest, amount_input(digest:)].any? do |candidate|
            source[:human_proof] == yield(state:, thread:, anchor:, digest: candidate)
          end

          matcher(id: current[:id], proposed:)
        end

        # A verified amendment can ground the next amount. Its marker cannot
        # resume dialogue or select an earlier question after the epoch change.
        def self.amount_input(digest:, **) = ['reviewed_amount', digest]

        def self.direct_input?(frame:, **)
          params = frame.metadata
          frame.channel_id.to_s == 'api' && frame.content_type.to_s == 'text' &&
            params[:cold_human] == true && params[:event_key] && !params[:in_reply_to]
        end
        private_class_method :direct_input?

        def self.source_input(current:, profile:, count:)
          fact = profile.partnership.standing_facts.find { |row| row[:id] == current[:id] }
          fields = %i[kind scope topic value source]
          return unless fact && fact.values_at(*fields) == current.values_at(*fields)
          return if fact.values_at(:deliverable_requirement, :evidence_requirement, :review_requirement).any?
          return unless fact[:evidence_ids].one?

          event = fact[:evidence_ids].first
          profile.context[:last_inputs].last(count).find { |row| row[:id] == event && row[:human_proof] }
        end
        private_class_method :source_input

        def self.measures(content:, label:, **)
          pattern = Legion::Extensions::Agentic::Language::PartnerInsights::Grounding::QUANTITY
          previous = label.scan(pattern)
          return if previous.empty?

          amounts = content.scan(pattern)
          return unless previous.size == amounts.size

          proposed = label.gsub(pattern).with_index { |_, i| amounts[i] }
          return unless same_measure?(previous: label, revised: proposed)

          [content.gsub(pattern).with_index { |_, i| previous[i] }, proposed.freeze]
        end
        private_class_method :measures

        def self.matcher(id:, proposed:)
          ->(ref:, value:) { ref == id && value == proposed }
        end
        private_class_method :matcher

        def self.reviewed(view:, review:, proof:, turn:, **)
          return {} unless proof&.dig(:success)
          return {} unless turn[:concepts]&.one?

          item = turn[:concepts].first
          return {} unless item.values_at(:kind, :action, :source) == %w[need correct explicit]
          return {} unless (item.keys - Legion::Extensions::Agentic::Language::PartnerInsights::CONCEPT_FIELDS).empty?

          candidates = review.dig(:input, :candidates)
          return {} unless candidates&.one?

          chosen = candidates.first
          return {} unless chosen.values_at(:group, :purpose) == %w[concepts standing_condition]
          return {} unless chosen[:proposal] == item.slice(:kind, :action, :scope, :topic, :value, :source)

          source = citation(chosen:, item:, human: review.dig(:input, :human), condition: view[:match])
          return {} unless source == :restated || (source && view[:status] == :queued)

          bytes = chosen[:evidence].bytesize if source == :restated
          { condition: new(item:, prior: chosen[:prior], bytes:) }
        end

        def self.citation(chosen:, item:, human:, condition:, **)
          prior = chosen[:prior]
          return false unless prior.is_a?(Hash) && prior[:value].is_a?(String)
          return false unless prior.slice(:kind, :scope, :topic) == item.slice(:kind, :scope, :topic)
          return :restated if chosen[:evidence] == human && condition&.call(ref: item[:ref], value: item[:value])

          grounding = Legion::Extensions::Agentic::Language::PartnerInsights::Grounding
          grounding.condition_subject?(prior:, evidence: chosen[:evidence])
        end
        private_class_method :citation

        def initialize(item:, prior:, bytes:)
          @change = ::Ractor.make_shareable(item, copy: true)
          @prior = ::Ractor.make_shareable(prior, copy: true)
          @bytes = bytes
        end
        private_class_method :new

        def replaced?(profile:, token:, **)
          limits = Legion::Settings[:extensions][:agentic][:language][:partner]
          return false unless @bytes && limits[:max_recent_messages].positive? && @bytes <= limits[:max_recent_bytes]

          fields = %i[kind source scope topic value]
          profile.partnership.standing_facts.one? do |fact|
            fact[:evidence_ids] == [token] && fact.values_at(*fields) == @change.values_at(*fields)
          end
        end

        def active?(profile:, key:, turn:, **)
          return false unless turn[:concepts] == [@change] && key[:preferences] == [] && key[:signals] == []
          return false unless key[:revision] == profile.partnership.revision(conversation: key[:conversation])

          current = profile.partnership.standing_facts.find { |row| row[:id] == @change[:ref] }
          return false unless current && current[:source] == 'explicit'
          return false unless @prior == current.slice(:kind, :topic, :scope, :value)
          return false unless current.slice(:kind, :topic, :scope) == @change.slice(:kind, :topic, :scope)
          return false if current.values_at(:deliverable_requirement, :evidence_requirement, :review_requirement).any?

          self.class.same_measure?(previous: current[:value], revised: @change[:value])
        end

        # Compare the approved labels, never parse the person's wording again.
        # Preserve units, signs and every other qualifier in the active value.
        def self.same_measure?(previous:, revised:, **)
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

        def self.magnitude(amount)
          digits = amount.scan(Legion::Extensions::Agentic::Language::PartnerInsights::Grounding::TERMS)
          Rational(digits.join('.'), exception: false) || digits
        end
        private_class_method :magnitude
      end
    end
  end
end
