# frozen_string_literal: true

require 'legion/apollo/local/reference'
require 'legion/extensions/knowledge/helpers/local_reference'
require 'legion/extensions/apollo/helpers/reference_evidence'
require 'legion/logging/helper'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class Mind
      # Volatile, explicit grants from a trusted local caller. Neither language
      # interpretation nor a model tool can approve access to a file or a corpus.
      module References
        include Legion::Logging::Helper

        def approve_reference(identity:, content:, sha256:, project: nil, approved: false, **)
          partner = reference_partner(identity, project)
          return { approved: false, reason: :unfamiliar } unless partner

          grant = Legion::Apollo::Local.approve_reference(scope: partner.scope, approved: approved,
                                                          content: content, sha256: sha256)
          return { approved: false, reason: :invalid_grant } unless grant

          limit = Legion::Settings[:gaia][:learning][:context][:max_grants]
          return { approved: false, reason: :capacity } if !@references.key?(grant.id) && @references.size >= limit

          @references[grant.id] = { owner: @store.owner_key(identity: identity), scope: partner.scope, grant: grant }
          { approved: true, document_id: grant.id }
        end

        def revoke_reference!(identity:, document_id:, project: nil, **)
          partner = reference_partner(identity, project)
          return { revoked: false } unless partner && @references.dig(document_id, :scope) == partner.scope

          @references.delete(document_id)
          { revoked: true }
        end

        # Matching a paragraph is relevant to an investigation, not a proof of
        # its conclusions. Return the exact passage only to the authorized caller.
        def reference_evidence(identity:, goal_id:, project: nil, **)
          partner = reference_partner(identity, project)
          return { available: false, matches: [] } unless partner

          records = partner.report
          goal = records[:pursuits].find { |row| row[:id] == goal_id }
          fact = records[:concepts].find { |row| row[:id] == goal[:need_id] } if goal && !goal[:paused]
          return { available: false, matches: [] } unless fact

          grants = references_for(owner: @store.owner_key(identity: identity), scope: partner.scope)
          matches = Legion::Extensions::Apollo::Helpers::ReferenceEvidence.reference_evidence(
            scope: partner.scope, references: grants, cues: [fact[:topic], *fact[:cues]].uniq,
            &Legion::Extensions::Knowledge::Helpers::LocalReference.method(:matches)
          )
          { available: true, gaia_private: true, matches: matches }
        end

        private

        def references_for(owner:, scope:)
          @references.values.filter_map { |row| row[:grant] if row[:owner] == owner && row[:scope] == scope }
        end

        def reference_partner(identity, project)
          return unless valid_project?(project)

          state = @store.read(identity: identity)
          return unless state

          experience(state, project)&.partnership
        end

        def forget_references(identity)
          owner = @store.owner_key(identity: identity)
          @references.delete_if { |_id, row| row[:owner] == owner }
        end
      end
    end
  end
end
