# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class Mind
      # Reuse the last selection's scoped revision. A reference can affect an
      # existing need, but cannot establish a need, consent or a human event.
      module Reconsideration
        include Legion::Logging::Helper

        def reconsider_owner(identity:, context_key:, **)
          state = @store.read(identity: identity)
          context = state&.fetch(:contexts)&.find { |row| row[:key] == context_key }
          reconsider_context(identity, state, context) if context
        end

        private

        def reconsider_context(identity, state, context)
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

            partner.refresh(imprint: profile.imprint)
            { recorded: reconsideration_allowed?(identity) && original.eligibility_revision == revision }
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
