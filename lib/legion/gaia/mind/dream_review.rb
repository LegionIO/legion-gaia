# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/extensions/agentic/language/helpers/dream'
require 'legion/gaia/settings'

module Legion
  module Gaia
    class Mind
      # A journal can prompt reconsideration of an existing check. It supplies
      # neither the evidence, the permission to run it, nor its outcome.
      module DreamReview
        include Legion::Logging::Helper

        REVIEW_FIELDS = %i[at disposition fingerprints revision scope source].freeze

        class << self
          include Legion::Logging::Helper

          def valid_history?(context:, **)
            entries = context.fetch(:dream_reviews, [])
            entries.is_a?(Array) && entries.size <= Legion::Gaia::Settings::MIND_RECORD_LIMIT &&
              entries.all? { |entry| valid_review?(entry: entry) }
          end

          private

          def valid_review?(entry:)
            return false unless entry.is_a?(Hash) && entry.size == REVIEW_FIELDS.size
            return false unless (entry.keys - REVIEW_FIELDS).empty?
            return false unless entry[:at].is_a?(Integer) && entry[:at].positive?
            return false unless %w[mechanical llm].include?(entry[:source])
            return false unless %w[reviewed proposed].include?(entry[:disposition])

            fields = entry[:fingerprints]
            return false unless fields.is_a?(Hash) && fields.any?
            return false unless (fields.keys - Legion::Extensions::Agentic::Language::Helpers::Dream::FIELDS).empty?

            (entry.values_at(:scope, :revision) + fields.values).all? do |digest|
              digest.is_a?(String) && digest.ascii_only? && digest.match?(/\A[0-9a-f]{64}\z/)
            end
          end
        end

        # Prepare the local check outside SQLite. Only the writer can accept
        # this exact projection and create its replay marker.
        def commit_review(identity:, context_key:, clock:, dream:, entry:, pursue:, **)
          started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          state = @store.read(identity: identity)
          profile = dream_profile(state: state, context_key: context_key)
          unless profile
            log.debug { '[gaia] action=commit_review status=skipped reason=no_profile' }
            return { recorded: false }
          end

          revisions = review_bindings(profile) if dream[:review]
          proposal = review_proposal(state: state, profile: profile, dream: dream, entry: entry, pursue: pursue)
          if proposal == :stale
            log.debug { "[gaia] action=commit_review scope=#{context_key} status=stale reason=inputs_changed" }
            return { recorded: false }
          end

          event = ['dream_check', context_key, proposal.fetch(:id)] if proposal
          if event && @store.observed?(identity: identity, event: event)
            log.debug { "[gaia] action=propose_check scope=#{context_key} status=skipped reason=already_observed" }
            proposal = nil
            event = nil
          end
          receipt = dream_receipt(dream: dream, entry: entry, proposal: proposal)
          result = @store.update(identity: identity, event: event) do |live, _|
            target = live[:contexts].find { |row| row[:key] == context_key }
            valid = current_review?(live: live, state: state, profile: profile, target: target, grants: revisions)
            next { recorded: false } unless valid

            persist_review!(state: live, context: target, clock: clock, receipt: receipt, proposal: proposal)
          end

          if result[:recorded]
            elapsed_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - started) * 1000).round(1)
            log.info do
              goal = " goal_id=#{proposal[:goal_id]}" if proposal
              "[gaia] action=commit_review scope=#{context_key} source=#{receipt[:source]} " \
                "disposition=#{receipt[:disposition]} categories=#{receipt[:fingerprints].size} " \
                "elapsed_ms=#{elapsed_ms}#{goal}"
            end
          else
            log.debug do
              "[gaia] action=commit_review scope=#{context_key} status=skipped reason=#{result[:reason] || :stale}"
            end
          end
          result
        end

        private

        def current_review?(live:, state:, profile:, target:, grants:, **)
          target == profile.context && live[:history_epoch] == state[:history_epoch] &&
            (!grants || grants == review_bindings(profile))
        end

        def review_bindings(profile)
          scope = profile.partnership.reference_scope
          %i[reference release_check].map do |purpose|
            Legion::Gaia::Mind::ReleaseCheck.bindings(store: @store, scope: scope, purpose: purpose)
          end
        end

        def review_proposal(state:, profile:, dream:, entry:, pursue:)
          return unless dream[:review]

          report = profile.partnership.report
          goal = profile.agenda.review[:selected]
          agenda = dream_agenda(profile: profile, goal: goal)
          current, proposal = dream_review(profile: profile, goal: goal, owner: state[:owner], evidence: agenda,
                                           pursue: pursue)
          return :stale unless current == dream[:review]
          return unless proposal

          if review_held?(context: profile.context)
            log.debug { '[gaia] action=propose_check status=held reason=confirmation_required' }
            return
          end

          evidence = dream_evidence(profile: profile, report: report, agenda: agenda)
          revision = review_input(profile: profile, scope: dream[:scope], goal: goal, evidence: evidence)
          return :stale unless revision == dream[:revision]

          packed = Legion::Extensions::Agentic::Language::Helpers::Dream.project(tick_results: {}, evidence: evidence)
          expected = packed.transform_values { |items| @store.digest(parts: items) }
          return :stale unless entry[:fingerprints] == expected

          return proposal if admitted_agenda?(agenda: agenda, packed: packed)

          log.debug { '[gaia] action=propose_check status=skipped reason=incomplete_agenda' }
          nil
        end

        # A matching category digest only proves which items reached Language.
        # The agenda's own question and check must both be among those items.
        def admitted_agenda?(agenda:, packed:, **)
          %i[questions next_checks].all? do |field|
            required = agenda[field]
            required&.any? && (required - Array(packed[field])).empty?
          end
        end

        def dream_receipt(dream:, entry:, proposal:)
          receipt = dream.slice(:scope, :revision).merge(fingerprints: entry[:fingerprints],
                                                         source: entry[:source].to_s,
                                                         disposition: proposal ? 'proposed' : 'reviewed')
          if dream[:settled]
            expected = dream[:evidence].transform_values { |items| @store.digest(parts: items) }
            receipt[:settled] = dream[:settled] if expected == entry[:fingerprints]
          end
          receipt
        end

        def persist_review!(state:, context:, clock:, receipt:, proposal:)
          row = scheduled_projects(state: state).find { |item| item[:context_key] == context[:key] }
          return { recorded: false } unless row && row[:clock][:last_signal_at] == clock[:last_signal_at]
          return { recorded: false } unless clock[:last_dream_completed_at]

          row[:clock] = clock
          row.delete(:settled)
          row[:settled] = receipt[:settled] if receipt[:settled]
          entry = receipt.slice(*Legion::Gaia::Mind::DreamReview::REVIEW_FIELDS)
          entry[:at] = clock[:last_dream_completed_at]
          reviews = review_history(context: context, scope: entry[:scope], entry: entry)
          if proposal
            return { recorded: false } unless reviews.last == entry

            context[:pending_release_check] = proposal
            context[:pending] = true
          end
          { recorded: true }
        end

        def dream_profile(state:, context_key:, **)
          return unless state && state[:contexts].any? { |row| row[:key] == context_key }

          Legion::Gaia::Mind::Experience.new(store: @store, state: state, key: context_key,
                                             references: method(:references_for))
        end

        # Keep only category fingerprints from the same authorized scope.
        # A temporary zero limit disables both reading and recording.
        def review_history(context:, scope:, entry: nil, **)
          limits = Legion::Extensions::Agentic::Language.settings[:narrator]
          count = [limits[:dream_history_limit], limits[:max_journal_size],
                   Legion::Gaia::Settings::MIND_RECORD_LIMIT].min
          return [] if count.zero?

          entries = context.fetch(:dream_reviews, []).last(count)
          entries = [] unless entries.all? { |record| record[:scope] == scope }
          context[:dream_reviews] = (entries << entry).last(count) if entry
          entries
        end

        def review_input(profile:, scope:, goal:, evidence:, **)
          context = profile.context
          pending = context.slice(:pending_release_check, :pending_removals, :suspended_removals, :question, :work_due)
          cutoff = goal&.slice(:id, :revision, :evidence_ids, :deadline)
          @store.digest(parts: [scope, profile.partnership.revision, cutoff, evidence, pending])
        end

        def dream_preview(profile:, plan:, report:, prior:, preview:, generation:, **)
          if settled_review?(profile: profile, plan: plan, report: report)
            if prior&.dig(:settled) == preview[:revision]
              return preview.slice(:identity, :scope).merge(evidence: {}, unchanged: true)
            end

            preview[:settled] = preview[:revision]
          end
          history = review_history(context: profile.context, scope: preview[:scope])
          preview[:prior_fingerprints] = history.last&.fetch(:fingerprints) || {}
          cue = source_cue(goal: plan[:selected], schedule: prior, generation: generation)
          preview[:memory_cue] = cue if cue
          preview
        end

        # Only direct agenda observations carry an input token and signal
        # index. A forecast, a technical result or a journal cannot supply one.
        def source_cue(goal:, schedule:, generation:, **)
          return unless goal && goal[:status] == 'active' && schedule&.dig(:conversation)

          ids = goal[:evidence_ids].filter_map { |id| id[/\A([a-f0-9]{64})\.\d+\z/, 1] }.uniq
          return if ids.empty?

          { conversation: schedule[:conversation], generation: generation, events: ids }
        end

        def review_held?(context:, **)
          context[:pending_removals]&.any? || context[:suspended_removals]&.any?
        end

        def settled_review?(profile:, plan:, report:, **)
          context = profile.context
          return false if context[:pending] || context[:pending_release_check] || context[:question]
          return false if review_held?(context: context) || report[:hypotheses].any?
          return false if plan[:goals].any? { |goal| Legion::Gaia::Mind::Agenda::OPEN.include?(goal[:status]) }

          report[:pursuits].none? { |goal| %w[active ready].include?(goal[:status]) }
        end

        def dream_review(profile:, goal:, owner:, evidence:, pursue:, **)
          return if evidence.empty?

          fact = { id: goal[:id], topic: goal[:focus], cues: [goal[:domain]] }
          support = profile.partnership.bootstrap_support(fact: fact)
          return if support.empty?

          focus = goal[:focus].tr('_', ' ')
          evidence[:questions] = ["Does the approved local reference support the #{focus} check?"]
          proposal = release_check_proposal(profile: profile, goal: goal, owner: owner) if pursue
          log.debug do
            "[gaia] action=review_goal goal_id=#{goal[:id]} references=#{support.size} " \
              "pursue=#{pursue == true} eligible=#{!proposal.nil?}"
          end
          sources = support.map { |item| item.fetch(:id) }.sort
          parts = [profile.partnership.scope, goal[:id], goal[:revision], goal[:evidence_ids], sources,
                   proposal&.fetch(:id)]
          [@store.digest(parts: parts), proposal]
        end
      end
    end
  end
end
