# frozen_string_literal: true

require 'legion/extensions/agentic/executive/goal_management/helpers/pursuit_request'
require 'legion/extensions/agentic/executive/goal_management/helpers/research_review'
require 'legion/extensions/agentic/executive/goal_management/initiative_claims'
require 'legion/extensions/agentic/language/helpers/dream'
require 'legion/extensions/knowledge/helpers/approved_sources'
require 'legion/gaia/mind/experience'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # The owner can inspect all authorized attempts. A private review
      # sees only the observations used to produce the verified work.
      module GoalReview
        include Legion::Logging::Helper

        TURN_FIELDS = %i[id stage action attempt round status tool question summary assessment same_model current_plan
                         current_draft duration_ms outcome provided_to].freeze
        REVIEW_STAGE = { 'plan' => 'planning', 'work' => 'drafting', 'verify' => 'verification' }.freeze

        # Read the current owner snapshot once. A project never falls back
        # to the standing goal list, even when its own list is empty.
        def goal_review(identity:, goal_id:, project: nil, stage: nil, **)
          stages = Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::PursuitRequest::STAGES
          return { available: false, reason: :invalid_stage } unless stage.nil? || stages.include?(stage)
          return { available: false, reason: :invalid_project } unless valid_project?(project)

          state = @store.read(identity: identity)
          key = project ? @store.digest(parts: ['project', project]) : Legion::Gaia::Mind::Experience::GLOBAL
          context = state&.fetch(:contexts)&.find { |item| item[:key] == key }
          return { available: false, reason: :not_found } unless context

          partner = work_partnership(store: @store, state: state, context: context)
          goal = partner.reviewed_goals(goal_ids: [goal_id]).first
          return { available: false, reason: :not_found } unless goal

          view = reviewed_goal(goal:, project:)
          steps = (stage ? [stage] : stages).map { |name| reviewed_step(goal: goal, stage: name, stages: stages) }
          return { available: false, reason: :contained } unless @store.authorized?(identity: identity,
                                                                                    capability: :read)

          { available: true, goal: view, research_status: goal.fetch(:research_status),
            research_withheld: goal[:research_withheld] == true, steps: steps }
        end

        private

        # Report required checks without exposing reviewer conversations.
        def reviewed_goal(goal:, project:)
          view = goal.slice(:id, :status, :stage, :approach, :deliverable, :verified, :outcome, :attempts, :replans,
                            :requires_evidence, :source_status, :requires_review, :review_status, :next_action)
          reason = goal[:reason].to_s
          view[:reason] = reason.to_sym if goal[:requires_review] && %w[missing_review invalid_review].include?(reason)
          view[:scope] = project.nil? ? 'standing' : 'project'
          view[:objective] = goal.fetch(:objective) if project.nil?
          view
        end

        # Read the source binding before the writer. Executive checks
        # that the same draft and receipts still exist at commit.
        def apply_goal_feedback(identity:, project:, goal_id:, outcome:, evidence_id:, confirm:)
          sources = {}
          prior = nil
          rating = %w[helpful unhelpful].include?(outcome)
          if rating || outcome == 'retry'
            previous = @store.read(identity:)
            current = previous && experience(previous, project)
            if current
              sources = current.partnership.feedback_sources(goal_id:)
              prior = { context_key: current.context[:key], through: previous[:observations] }
            end
          end
          receipt = @store.feedback(identity:, kind: 'goal', evidence_id:, outcome:, confirm:,
                                    project:) do |state, token|
            profile = experience(state, project)
            next { recorded: false, reason: :project_capacity } unless profile
            if rating && !profile.partnership.grade_sources_match?(goal_id:, **sources)
              next { recorded: false, reason: :missing_evidence }
            end

            result = profile.partnership.record_feedback(goal_id:, outcome:, token:, **sources)
            next result if result[:recorded] || !Legion::Gaia::Mind::FEEDBACK.include?(outcome)

            profile.agenda.conclude(goal_id: goal_id, kind: outcome, token: token)
          end
          if prior && receipt[:recorded] && (sources[:stale_sources] || receipt[:review_retry])
            discard_turns(identity:, **prior)
          end
          receipt.except(:review_retry)
        end

        # Resolve approved passages once, after worker admission and outside
        # SQLite. The lease carries opaque matches and the revision of the
        # permissions, never the document, file path or original query.
        def work_sources(operation:, authorized:, **)
          scope = operation&.dig(:reference_scope)
          return unless scope && authorized&.call(operation[:owner])

          revision = work_source_revision(scope)
          binding = { scope: scope, revision: revision }
          return binding.freeze unless revision

          support = @store.current_work?(**operation.slice(:owner, :generation)) do |state|
            context = state[:contexts].find { |row| row[:key] == operation[:key] }
            next unless context && operation[:eligible].call(state: state, context: context)

            partner = work_partnership(store: @store, state: state, context: context)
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

        def initiative_claims(sources)
          claims = Legion::Extensions::Agentic::Executive::GoalManagement::InitiativeClaims
          return @initiative_claims ||= claims.new(store: @store, partnership: method(:work_partnership)) unless sources

          resolver = lambda do |owner:, scope:, cues: nil|
            next [] unless sources[:query] && current_sources?(sources)
            next [] unless sources[:query] == @store.digest(parts: [owner, scope, cues])

            sources.fetch(:matches)
          end
          claims.new(store: @store, partnership: ->(**entry) { work_partnership(**entry, references: resolver) })
        end

        def reviewed_step(goal:, stage:, stages:, **)
          turns = goal.fetch(:research_turns).filter_map do |turn|
            next unless turn[:stage] == stage

            sources = turn.fetch(:sources).map { |item| item.slice(:id, :digest) }
            turn.slice(*TURN_FIELDS).merge(sources: sources)
          end
          status = step_status(goal: goal, stage: stage, stages: stages, turns: turns)
          step = { stage: stage, status: status, turns: turns }
          if stage == 'work' && goal[:research_status] == 'legacy'
            step[:references] = goal.fetch(:research).map do |call|
              sources = call.fetch(:sources).map { |item| item.slice(:id, :digest) }
              call.slice(:id, :tool).merge(sources: sources)
            end
          end
          step
        end

        def step_status(goal:, stage:, stages:, turns:, **)
          return 'completed' if goal[:verified] || goal[:outcome] == 'unhelpful'
          return 'blocked' if turns.last&.fetch(:outcome) == 'blocked'

          position = stages.index(goal[:stage])
          return 'closed' unless position
          return 'current' if stage == goal[:stage]

          stages.index(stage) < position ? 'completed' : 'pending'
        end

        # A completed goal can still appear in an earlier narration. Check its
        # permissions without inserting those old findings back into the prompt.
        def dream_research_access(profile:, report:, pursuit:, evidence:, **)
          previous = profile.context.fetch(:dream_reviews, []).any? do |row|
            row[:fingerprints].key?(:tool_observations)
          end
          selected = pursuit&.dig(:id)
          ids = report[:pursuits].filter_map do |goal|
            return :withheld if goal.values_at(:source_status, :review_status).include?('withheld')

            goal[:id] if goal[:verified] && (previous || selected == goal[:id] || goal[:research])
          end
          return if ids.empty?

          goals = profile.partnership.reviewed_goals(goal_ids: ids)
          return :withheld unless goals.size == ids.size

          restrictions = goals.filter_map do |goal|
            add_dream_research!(goal: goal, evidence: evidence) if goal[:id] == selected
            review_restriction(goal: goal) if goal[:research_withheld]
          end
          restrictions unless restrictions.empty?
        end

        # A partial view cannot authorize a journal that described different
        # tools. Ordinary additions to an unrestricted goal preserve continuity.
        def review_restriction(goal:, **)
          permitted = goal[:research_status] == 'legacy' ? goal.fetch(:research) : goal.fetch(:research_turns)
          @store.digest(parts: ['research', goal[:id], goal[:research_status], permitted.map { |row| row[:id] }])
        end

        # A personal review may reflect on findings that contributed to this
        # exact artifact. Only the owner review can see the original questions.
        def add_dream_research!(goal:, evidence:, **)
          return unless goal[:verified]

          turns = goal.fetch(:research_turns).select { |turn| contributed?(turn: turn) }
          items = turns.map { |turn| "During #{REVIEW_STAGE.fetch(turn[:stage])}, #{turn[:summary]}" }
          if goal[:research_status] == 'legacy'
            names = Legion::Extensions::Agentic::Executive::RESEARCH_OPERATIONS
            items = goal.fetch(:research).map do |call|
              name = names.key(call.fetch(:tool)).to_s.capitalize
              count = call.fetch(:sources).size
              "#{name} supplied #{count} cited #{count == 1 ? 'source' : 'sources'} during drafting."
            end
          end
          fit_research!(evidence: evidence, items: items, turns: turns, goal: goal) if items.any?
        end

        def contributed?(turn:, **)
          stage = turn[:stage]
          completed = Legion::Extensions::Agentic::Executive::GoalManagement::Helpers::ResearchReview::COMPLETIONS
          return false unless turn[:status] == 'observed' && turn[:outcome] == completed.fetch(stage)
          return false unless turn[:provided_to].include?(stage) && turn[:sources].any?

          case stage
          when 'plan' then turn[:current_plan]
          when 'work' then turn[:current_draft]
          when 'verify' then true
          end
        end

        def fit_research!(evidence:, items:, turns:, goal:, **)
          narrator = Legion::Extensions::Agentic::Language::Helpers::Dream
          baseline = narrator.project(tick_results: {}, evidence: evidence)
          packed = narrator.project(tick_results: {}, evidence: evidence.merge(tool_observations: items))
          return unless packed[:tool_observations] && baseline.all? { |key, value| value == packed[key] }

          evidence[:tool_observations] = packed[:tool_observations]
          return unless unresolved_check?(turns: turns, items: items, visible: packed[:tool_observations])

          cue = "Find a different source to check the disputed #{goal[:topic]} result."
          proposal = evidence.merge(next_checks: Array(evidence[:next_checks]) | [cue])
          check = narrator.project(tick_results: {}, evidence: proposal)
          return unless check[:next_checks]&.include?(cue)
          return unless packed.all? { |key, rows| (rows - Array(check[key])).empty? }

          evidence[:next_checks] = proposal[:next_checks]
        end

        def unresolved_check?(turns:, items:, visible:, **)
          dispute = turns.rindex do |turn|
            turn[:stage] == 'work' && %w[disagreement unresolved].include?(turn[:assessment])
          end
          return false unless dispute && visible.include?(items.fetch(dispute))

          checks, earlier = turns.partition { |turn| turn[:stage] == 'verify' }
          original = earlier.flat_map { |turn| turn[:sources] }
          # A second lookup can find the same passage under a different ID,
          # or a revision of the original source. Neither is independent.
          checks.flat_map { |turn| turn[:sources] }.all? do |source|
            original.any? { |prior| prior[:id] == source[:id] || prior[:digest] == source[:digest] }
          end
        end
      end
    end
  end
end
