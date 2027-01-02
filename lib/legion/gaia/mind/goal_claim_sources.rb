# frozen_string_literal: true

module Legion
  module Gaia
    class Mind
      # Couples an admitted claim to its current source reader without adding
      # a second persistence or authorization path.
      module GoalClaimSources
        private

        def work_sources(operation:, authorized:, subjects: nil, **)
          scope = operation&.dig(:reference_scope)
          return unless scope && authorized&.call(operation[:owner])

          revision = work_source_revision(scope)
          binding = { scope: scope, revision: revision }
          return binding.freeze unless revision

          support = @store.current_work?(**operation.slice(:owner, :generation)) do |state|
            context = state[:contexts].find { |row| row[:key] == operation[:key] }
            next unless context && operation[:eligible].call(state: state, context: context)

            partner = work_partnership(store: @store, state: state, context: context, subjects: subjects)
            partner.reference_matches if partner.reference_scope == scope
          end
          binding.merge(support || {}).freeze
        end

        def work_source_revision(scope)
          policy = Legion::Settings[:extensions]
          coldstart = policy[:coldstart]
          return unless coldstart[:enabled] == true && policy[:knowledge][:enabled] == true

          sources = Legion::Extensions::Knowledge::Helpers::ApprovedSources
          files = sources.current_revisions(agent_id: @agent_id, scope: scope)
          local = @references.get.values.filter_map { |row| row[:revision] if row[:scope] == scope }
          return if files.empty? && local.empty?

          limits = coldstart.slice(:max_references, :max_candidates)
          bytes = Legion::Settings[:apollo]&.dig(:local, :reference_max_bytes)
          @store.digest(parts: [files, local, limits, bytes, policy[:knowledge][:local_reference]])
        end

        def current_sources?(sources)
          !sources || work_source_revision(sources[:scope]) == sources[:revision]
        end

        def initiative_claims(sources, subjects = nil)
          claims = Legion::Extensions::Agentic::Executive::GoalManagement::InitiativeClaims
          unless sources || subjects
            return @initiative_claims ||= claims.new(store: @store,
                                                     partnership: method(:work_partnership))
          end

          resolver = source_resolver(sources)
          claims.new(store: @store, partnership: lambda do |**entry|
            entry[:references] = resolver if resolver
            entry[:subjects] = subjects if subjects
            work_partnership(**entry)
          end)
        end

        def source_resolver(sources)
          return unless sources

          lambda do |owner:, scope:, cues: nil|
            next [] unless sources[:query] && current_sources?(sources)
            next [] unless sources[:query] == @store.digest(parts: [owner, scope, cues])

            sources.fetch(:matches)
          end
        end
      end
    end
  end
end
