# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/settings'
require 'legion/gaia/mind/question_reconsideration'

module Legion
  module Gaia
    class Mind
      # Reuse the last selection's scoped revision. A reference can affect an
      # existing need, but cannot establish a need, consent or a human event.
      module Reconsideration
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::QuestionReconsideration

        def reconsider_owner(identity:, context_key:, **)
          state = @store.read(identity: identity)
          context = state&.fetch(:contexts)&.find { |row| row[:key] == context_key }
          reconsider_questions(identity: identity, state: state, context: context) if context
          reconsider_context(identity, state, context) if context
        end

        private

        def reconsider_context(identity, state, context)
          restore_check_credit(identity:, state:, context:)
          previous = context[:eligibility_revision]
          return unless previous && state[:observations].positive? && eligible_context?(context, identity)

          key = context.fetch(:key)
          # Open only current operator grants before taking the writer
          # transaction. The scoped callback checks revisions on every use.
          references = turn_references(identity: identity, key: key)
          original = Legion::Gaia::Mind::Partnership.new(store: @store, state: state, context: context,
                                                         references: references)
          revision = original.eligibility_revision
          return unless revision && revision != previous

          @store.update(identity: identity) do |current, _|
            next { recorded: false } unless current[:generation] == state[:generation]

            row = current[:contexts].find { |item| item[:key] == key }
            next { recorded: false } unless row && row[:eligibility_revision] == previous

            profile = Legion::Gaia::Mind::Experience.new(store: @store, state: current, key: key,
                                                         references: references)
            partner = profile.partnership
            next { recorded: false } unless partner.revision == original.revision && reconsideration_allowed?(identity)
            next { recorded: false } unless partner.eligibility_revision == revision

            partner.refresh(imprint: Legion::Gaia::Mind::Experience.imprint_for(state: current))
            { recorded: reconsideration_allowed?(identity) && original.eligibility_revision == revision }
          end
        end

        # Only trusted restoration runs this check. Resolve current passages
        # before taking the local writer and never while selecting a new need.
        def restore_check_credit(identity:, state:, context:)
          return unless context[:goal_research]&.any? || context.key?(:excluded_source_checks)
          return unless reconsideration_allowed?(identity)

          partner = Legion::Gaia::Mind::Partnership.new(store: @store, state:, context:)
          excluded = partner.restored_check_exclusions
          return if excluded == context.fetch(:excluded_source_checks, [])

          key = context.fetch(:key)
          result = @store.update(identity:) do |live, _|
            unless live[:generation] == state[:generation] && reconsideration_allowed?(identity)
              next { recorded: false }
            end

            row = live[:contexts].find { |item| item[:key] == key }
            next { recorded: false } unless row && row == context

            if excluded.empty?
              row.delete(:excluded_source_checks)
            else
              row[:excluded_source_checks] = excluded
            end
            { recorded: true }
          end
          log.debug do
            "[gaia] action=restore_check_credit recorded=#{result[:recorded]} scope=#{key} excluded=#{excluded.size}"
          end
        end

        def eligible_context?(context, identity)
          return false if context[:work_due] || context[:pending_release_check]
          return false if context[:pending_removals]&.any? || context[:suspended_removals]&.any?

          reconsideration_allowed?(identity) && @installation&.firmware_loaded
        end

        def reconsideration_allowed?(identity)
          config = Legion::Settings[:gaia]
          learning = config[:learning]
          return false unless @store.current? && config[:enabled] == true && learning[:enabled] == true
          return false unless learning[:prepare_on_idle] == true && learning[:pursue_goals] == true
          return false unless Legion::Settings[:extensions][:coldstart][:enabled] == true

          %i[read learn pursue].all? { |capability| @store.authorized?(identity: identity, capability: capability) }
        end
      end
    end
  end
end
