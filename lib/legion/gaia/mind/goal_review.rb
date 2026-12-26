# frozen_string_literal: true

require 'legion/extensions/agentic/executive/goal_management/helpers/pursuit_request'
require 'legion/extensions/agentic/executive/goal_management/helpers/research_review'
require 'legion/extensions/agentic/executive/goal_management/initiative_claims'
require 'legion/extensions/agentic/language/helpers/dream'
require 'legion/extensions/knowledge/helpers/approved_sources'
require 'legion/gaia/mind/experience'
require 'legion/gaia/mind/goal_feedback'
require 'legion/gaia/mind/goal_sources'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # The owner can inspect all authorized attempts. A private review
      # sees only the observations used to produce the verified work.
      module GoalReview
        include Legion::Logging::Helper
        include Legion::Gaia::Mind::GoalFeedback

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

          view = reviewed_goal(goal:, project:, stage:, partner:)
          steps = (stage ? [stage] : stages).map { |name| reviewed_step(goal: goal, stage: name, stages: stages) }
          return { available: false, reason: :contained } unless @store.authorized?(identity: identity,
                                                                                    capability: :read)

          { available: true, goal: view, research_status: goal.fetch(:research_status),
            research_withheld: goal[:research_withheld] == true, steps: steps }
        end

        private

        # Report required checks without exposing reviewer conversations.
        def reviewed_goal(goal:, project:, stage:, partner:)
          view = goal.slice(:id, :status, :stage, :approach, :deliverable, :verified, :outcome, :attempts, :replans,
                            :requires_evidence, :source_status, :requires_review, :review_status, :next_action)
          view.delete(:next_action) if goal[:reason].to_s == 'unsupported_details'
          view.merge!(Legion::Gaia::Mind::GoalSources.reason_fields(row: goal))
          view[:scope] = project.nil? ? 'standing' : 'project'
          view[:objective] = goal.fetch(:objective) if project.nil?
          if project.nil? && stage.nil? && goal[:outcome_ids]
            selection = partner.selection_evidence(goal: goal)
            view[:selection] = selection if selection
          end
          view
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
          calls = Array(goal[:research_calls]).filter_map do |call|
            call.slice(:id, :attempt, :round, :tool, :status, :outcome) if call[:stage] == stage
          end
          status = step_status(goal:, stage:, stages:, outcome: (turns.last || calls.last)&.dig(:outcome))
          step = { stage: stage, status: status, turns: turns }
          step[:calls] = calls if calls.any?
          if stage == 'work' && goal[:research_status] == 'legacy'
            step[:references] = goal.fetch(:research).map do |call|
              sources = call.fetch(:sources).map { |item| item.slice(:id, :digest) }
              call.slice(:id, :tool).merge(sources: sources)
            end
          end
          step
        end

        def step_status(goal:, stage:, stages:, outcome:, **)
          return 'completed' if goal[:verified] || goal[:outcome] == 'unhelpful'
          return 'blocked' if outcome == 'blocked'

          position = stages.index(goal[:stage])
          return 'closed' unless position
          return 'current' if stage == goal[:stage]

          stages.index(stage) < position ? 'completed' : 'pending'
        end

        # A completed goal can still appear in an earlier narration. Check its
        # permissions without inserting those old findings back into the prompt.
        def dream_research_access(profile:, report:, pursuit:, evidence:, feedback: nil, **)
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
            add_dream_research!(goal:, pursuit:, report:, evidence:, feedback:) if goal[:id] == selected
            review_restriction(goal: goal) if goal[:research_withheld]
          end
          restrictions unless restrictions.empty?
        end

        # Both owner reads must describe the same work. A similar count from
        # a different tool call, source revision or retired draft cannot qualify.
        def measured_checklist?(goal:, pursuit:, turns:)
          return false unless turns.one?
          return false unless goal.values_at(:status, :stage, :deliverable) == %w[ready feedback checklist]
          return false unless goal[:review_basis] == 'model_and_text_checks' && goal[:research_status] == 'recorded'
          return false if goal.values_at(:paused, :forget_pending, :research_withheld).any?
          return false if goal.values_at(:source_status, :review_status).include?('withheld')

          fields = %i[id need_id revision evidence_ids stage status deliverable objective verified review_basis replans]
          return false unless pursuit.slice(*fields) == goal.slice(*fields)

          turn = turns.first
          return false unless turn[:stage] == 'work' && turn[:sources].one?
          return false unless turn[:tool] == Legion::Extensions::Agentic::Executive::SYNAPSE_REFLECTION

          pursuit[:research] == [turn.slice(:id, :tool, :sources)]
        end

        # A partial view cannot authorize a journal that described different
        # tools. Ordinary additions to an unrestricted goal preserve continuity.
        def review_restriction(goal:, **)
          permitted = goal[:research_status] == 'legacy' ? goal.fetch(:research) : goal.fetch(:research_turns)
          @store.digest(parts: ['research', goal[:id], goal[:research_status], permitted.map { |row| row[:id] }])
        end

        # A personal review may reflect on findings that contributed to this
        # exact artifact. Only the owner review can see the original tool queries.
        def add_dream_research!(goal:, evidence:, pursuit: nil, report: nil, feedback: nil, **)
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
          return if items.empty?

          fit_research!(evidence:, items:, turns:, goal:)
          return unless pursuit && report
          return unless evidence[:tool_observations] == items && measured_checklist?(goal:, pursuit:, turns:)

          return unless Legion::Gaia::Mind::GoalSources.distinct_review?(pursuit:, report:)

          fit_requested_checks!(goal:, report:, evidence:, feedback:)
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
