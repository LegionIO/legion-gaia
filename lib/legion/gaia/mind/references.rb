# frozen_string_literal: true

require 'legion/apollo/local/reference'
require 'legion/extensions/coldstart/helpers/reference'
require 'legion/extensions/knowledge/helpers/approved_sources'
require 'legion/extensions/knowledge/helpers/local_reference'
require 'legion/extensions/apollo/helpers/reference_evidence'
require 'legion/logging/helper'
require 'legion/gaia/settings'
require 'legion/gaia/mind/reconsideration'

module Legion
  module Gaia
    class Mind
      # Only trusted in-process approvals and exact, current operator bindings
      # authorize a lookup. Neither a turn nor a tool can designate a file.
      module References
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::Reconsideration

        def bootstrap_scope(identity:, project: nil, **)
          reference_partner(identity, project, empty: true)&.reference_scope
        end

        def bootstrap_owner(identity:, project: nil, **)
          return { success: false, reason: :invalid_scope } unless valid_project?(project)

          # A trusted personal boot may initialize the private context. It
          # contributes neither a human event nor evidence for a preference.
          result = @store.update(identity: identity) do |state|
            size = state[:contexts].size
            profile = experience(state, project)
            next { recorded: false, reason: :project_capacity } unless profile

            { recorded: state[:contexts].size > size, success: true, scope: profile.partnership.reference_scope,
              imprint: Legion::Gaia::Mind::Experience.imprint_for(state:), observations: state[:observations],
              context_key: profile.context[:key] }
          end
          return { success: false, reason: result[:reason] } unless result[:success]

          grants = references_for(owner: @store.owner_key(identity: identity), scope: result[:scope])
          key = result.delete(:context_key)
          reconsider_owner(identity: identity, context_key: key) if result[:observations].positive?
          log.debug do
            "[gaia] action=bootstrap_owner observations=#{result[:observations]} references=#{grants.size}"
          end
          result.except(:recorded).merge(preferences: mesh_preferences(identity).size, references: grants.size)
        end

        def restore_owner(identity:, **)
          state = @store.read(identity: identity)
          return unless state

          references = state[:contexts].sum do |context|
            reconsider_context(identity, state, context)
            partner = Legion::Gaia::Mind::Partnership.new(store: @store, state: state, context: context)
            reference_count(owner: state[:owner], scope: partner.reference_scope)
          end
          { profiles: 1, preferences: mesh_preferences(identity).size, references: references }
        end

        def approve_reference(identity:, content:, sha256:, project: nil, approved: false, **)
          return { approved: false, reason: :contained } unless @store.authorized?(identity: identity,
                                                                                   capability: :learn)

          previous = @references.get
          partner = reference_partner(identity, project, empty: true)
          return { approved: false, reason: :unfamiliar } unless partner

          grant = Legion::Apollo::Local.approve_reference(scope: partner.reference_scope, approved: approved,
                                                          content: content, sha256: sha256)
          unless grant
            log.warn('[gaia] action=approve_reference status=rejected reason=invalid_grant')
            return { approved: false, reason: :invalid_grant }
          end
          return { approved: false, reason: :contained } unless @store.authorized?(identity: identity,
                                                                                   capability: :learn)

          row = { owner: @store.owner_key(identity: identity).freeze, scope: partner.reference_scope.freeze,
                  grant: grant, revision: SecureRandom.hex(32).freeze }.freeze
          limit = Legion::Settings[:gaia][:learning][:context][:max_grants]
          @references.update do |current|
            next current if current.key?(grant.id)
            return { approved: false, reason: :capacity } if current.size >= limit

            unless previous.equal?(current)
              return { approved: false, reason: :revoked } if previous.key?(grant.id)

              latest = reference_partner(identity, project, empty: true)
              return { approved: false, reason: :unfamiliar } unless latest&.reference_scope == row[:scope]
            end

            current.merge(grant.id => row).freeze
          end
          log.info { "[gaia] action=approve_reference approved=true document_id=#{grant.id}" }
          { approved: true, document_id: grant.id }
        end

        def revoke_reference!(identity:, document_id:, project: nil, **)
          grant = @references.get[document_id]
          partner = reference_partner(identity, project, empty: true)
          unless partner && grant && grant[:scope] == partner.reference_scope
            log.debug do
              "[gaia] action=revoke_reference revoked=false document_id=#{document_id} reason=no_matching_grant"
            end
            return { revoked: false }
          end

          @references.update do |current|
            return { revoked: false } unless current[document_id].equal?(grant)

            current.except(document_id).freeze
          end
          log.info { "[gaia] action=revoke_reference revoked=true document_id=#{document_id}" }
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

          # Operator file bindings permit matching only. Only an explicitly
          # supplied in-process grant can return a paragraph to this caller.
          approved = @references.get
          grants = references_for(owner: @store.owner_key(identity: identity), scope: partner.reference_scope,
                                  grants: [])
          matches = Legion::Extensions::Apollo::Helpers::ReferenceEvidence.reference_evidence(
            scope: partner.reference_scope, references: grants, cues: partner.reference_cues(fact:),
            &Legion::Extensions::Knowledge::Helpers::LocalReference.method(:matches)
          )
          latest = reference_partner(identity, project)
          return { available: false, matches: [] } unless latest&.reference_scope == partner.reference_scope

          current = @references.get
          matches = matches.select do |match|
            id = match[:document_id]
            approved.key?(id) && approved[id].equal?(current[id])
          end
          log.debug do
            "[gaia] action=reference_evidence goal_id=#{goal_id} grants=#{grants.size} matches=#{matches.size}"
          end
          { available: true, gaia_private: true, matches: matches }
        end

        private

        def turn_references(identity:, project: nil, key: nil)
          return unless Legion::Settings[:extensions][:coldstart][:enabled] == true

          state = @store.read(identity: identity, empty: true)
          return unless state

          key ||= project.nil? ? Legion::Gaia::Mind::Experience::GLOBAL : @store.digest(parts: ['project', project])
          context = state[:contexts].find { |row| row[:key] == key }
          partner = Legion::Gaia::Mind::Partnership.new(store: @store, state: state, context: context || { key: key })
          selected = partner.reference_scope
          grants = Legion::Extensions::Knowledge::Helpers::ApprovedSources.current(agent_id: @agent_id, scope: selected)
          lambda do |owner:, scope:, cues: nil|
            next [] unless owner == state[:owner] && scope == selected

            references_for(owner: owner, scope: scope, cues: cues, grants: grants)
          end
        end

        def references_for(owner:, scope:, cues: nil, grants: nil)
          return [] unless Legion::Settings[:extensions][:knowledge][:enabled] == true
          return [] if cues && Legion::Settings[:extensions][:coldstart][:enabled] != true

          grants ||= Legion::Extensions::Knowledge::Helpers::ApprovedSources.current(agent_id: @agent_id, scope: scope)
          revisions = Legion::Extensions::Knowledge::Helpers::ApprovedSources.current_revisions(
            agent_id: @agent_id, scope: scope
          ).dup
          active = grants.select { |grant| revisions.key?(grant.id) }
          @references.get.each_value do |row|
            next unless row[:owner] == owner && row[:scope] == scope

            grant = row[:grant]
            active << grant
            revisions[grant.id] = row[:revision]
          end
          active = active.uniq(&:id)
          return active unless cues

          candidates = Legion::Extensions::Coldstart::Helpers::Reference.candidates(
            scope: scope, references: active, cues: cues,
            matcher: Legion::Extensions::Knowledge::Helpers::LocalReference.method(:matches)
          )
          candidates.map do |row|
            revision = revisions.fetch(row[:document_id])
            row.merge(id: @store.digest(parts: [row[:id], revision]))
          end
        end

        def reference_count(owner:, scope:)
          return 0 unless Legion::Settings[:extensions][:coldstart][:enabled] == true
          return 0 unless Legion::Settings[:extensions][:knowledge][:enabled] == true

          operator = Legion::Extensions::Knowledge::Helpers::ApprovedSources.current_ids(agent_id: @agent_id,
                                                                                         scope: scope)
          local = @references.get.filter_map do |id, item|
            id if item.values_at(:owner, :scope) == [owner, scope]
          end
          (operator | local).size
        end

        def reference_partner(identity, project, empty: false)
          return unless valid_project?(project)

          state = @store.read(identity: identity, empty: empty)
          return unless state

          experience(state, project)&.partnership
        end

        def forget_references(identity)
          owner = @store.owner_key(identity: identity)
          @references.update { |current| current.reject { |_id, row| row[:owner] == owner }.freeze }
        end
      end
    end
  end
end
