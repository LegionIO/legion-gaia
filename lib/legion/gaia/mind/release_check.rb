# frozen_string_literal: true

require 'legion/apollo/local/reference'
require 'legion/extensions/agentic/executive/goal_management/release_check'
require 'legion/extensions/extinction/containment'
require 'legion/extensions/knowledge/helpers/approved_sources'
require 'legion/gaia/settings'
require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Only the journal can enqueue a proposal. The worker resolves it again
      # from the live relationship, agenda and two distinct operator grants.
      module ReleaseCheck
        include Legion::Logging::Helper

        DIGEST = /\A[0-9a-f]{64}\z/
        PROPOSAL = %i[id goal_id revision focus].freeze
        RECEIPT = %i[id task focus method success source at reference approval].freeze

        class << self
          include Legion::Logging::Helper

          def valid?(context:, **)
            return false if context.key?(:pending_release_check) && !proposal?(context[:pending_release_check])

            records = context.fetch(:release_measurements, [])
            records.is_a?(Array) && records.size <= Legion::Gaia::Settings::MIND_RECORD_LIMIT &&
              records.all? { |row| measurement?(row) } && records.uniq { |row| row[:id] }.size == records.size
          end

          # The scoped digests are useful only while both revisions remain
          # approved. Never persist the file name, source ID or sample data.
          def eligible(records:, store:, scope:, **)
            return [] if records.empty?

            references = bindings(store: store, scope: scope, purpose: :reference).values
            approvals = bindings(store: store, scope: scope, purpose: :release_check).values
            records.select { |item| references.include?(item[:reference]) && approvals.include?(item[:approval]) }
          end

          def bindings(store:, scope:, purpose:, **)
            revisions = Legion::Extensions::Knowledge::Helpers::ApprovedSources.current_revisions(
              agent_id: store.agent_id, scope: scope, purpose: purpose
            )
            revisions.to_h { |id, revision| [id, store.digest(parts: [scope, id, revision])] }
          end

          private

          def proposal?(item)
            item.is_a?(Hash) && item.size == PROPOSAL.size && (item.keys - PROPOSAL).empty? &&
              item.values_at(:id, :goal_id).all? { |value| digest?(value) } &&
              item[:revision].is_a?(Integer) && item[:revision].positive? &&
              Legion::Extensions::Agentic::Executive::GoalManagement::ReleaseCheck::FOCI.include?(item[:focus])
          end

          def measurement?(row)
            return false unless row.is_a?(Hash) && row.size == RECEIPT.size && (row.keys - RECEIPT).empty?
            return false unless row.values_at(:id, :reference, :approval).all? { |value| digest?(value) }
            return false unless row[:source] == 'verified' && row[:task] == 'release_review'

            checker = Legion::Extensions::Agentic::Executive::GoalManagement::ReleaseCheck
            return false unless checker::FOCI.include?(row[:focus]) && checker::METHODS.include?(row[:method])

            [true, false].include?(row[:success]) && row[:at].is_a?(Numeric) && row[:at].finite? && row[:at] >= 0
          end

          def digest?(value)
            value.is_a?(String) && value.ascii_only? && DIGEST.match?(value)
          end
        end

        # The claim and all capabilities are process local. Re-resolve the
        # owner before reading and again before committing a measurement.
        def advance_release_check(claim:, lock:, **, &permitted)
          owner = claim.fetch(:owner)
          subject = claim.slice(:owner, :generation)
          profile = lock.synchronize do
            next unless permitted.call

            @store.current_work?(**subject) { |state| check_profile(state, claim) }
          end
          return unless profile

          goal = profile.agenda.review[:selected]
          inputs = release_inputs(profile, goal, owner)
          return retire_release_check(claim, lock, permitted) unless inputs && inputs[:proposal] == claim[:proposal]

          return unless lock.synchronize { permitted.call }

          receipts = release_receipts(profile, inputs)
          return retire_release_check(claim, lock, permitted) if receipts.empty?

          result = lock.synchronize do
            next unless permitted.call

            @store.finish_checked_work(**subject, event_ids: receipts.keys) do |state, fresh|
              current = check_profile(state, claim)
              next unless current && current_release?(current, goal, inputs)
              next unless active_receipts?(receipts, inputs[:scope]) && permitted.call

              commit_measurements(current.context, receipts.values_at(*fresh))
            end
          end
          result || retire_release_check(claim, lock, permitted)
        end

        private

        def current_release?(profile, goal, inputs)
          profile.agenda.review[:selected] == goal && profile.partnership.reference_scope == inputs[:scope] &&
            profile.partnership.revision == inputs[:revision]
        end

        def check_profile(state, claim)
          context = state[:contexts].find { |row| row[:key] == claim[:context_key] }
          return unless context && context[:pending_release_check] == claim[:proposal]
          return unless claim[:operation_id] && context.dig(:goal_operation, :id) == claim[:operation_id]
          return unless context[:goal_operation].values_at(:kind, :status) == %w[check running]

          Legion::Gaia::Mind::Experience.new(store: @store, state: state, key: context[:key],
                                             references: method(:references_for))
        end

        def release_check_proposal(profile:, goal:, owner:, **)
          release_inputs(profile, goal, owner)&.fetch(:proposal)
        end

        def release_goal?(goal)
          return false unless goal && goal[:status] == 'active' && goal[:domain] == 'release_review'
          return false unless Legion::Settings[:gaia][:learning][:pursue_goals] == true

          Legion::Extensions::Agentic::Executive::GoalManagement::ReleaseCheck::FOCI.include?(goal[:focus]) &&
            Legion::Extensions::Extinction::Containment.allowed?(agent_id: @store.agent_id, capability: :pursue)
        end

        def release_inputs(profile, goal, owner)
          return unless release_goal?(goal)

          scope = profile.partnership.reference_scope
          revisions = Legion::Gaia::Mind::ReleaseCheck.bindings(store: @store, scope: scope, purpose: :reference)
          fact = { id: goal[:id], topic: goal[:focus], cues: [goal[:domain]] }
          support = profile.partnership.bootstrap_support(fact: fact).select { |row| revisions.key?(row[:document_id]) }
          return if support.empty?

          reference = support.min_by { |item| [-item.fetch(:matched_count), item.fetch(:id)] }
          source = release_source(scope, goal[:focus])
          return unless source

          bindings = { approval: source[:approval], reference: revisions.fetch(reference.fetch(:document_id)) }
          revision = profile.partnership.revision
          id = @store.digest(parts: [owner, scope, goal[:id], goal[:revision], goal[:evidence_ids], bindings, revision])
          proposal = { id: id, goal_id: goal[:id], revision: goal[:revision], focus: goal[:focus] }
          { proposal: proposal, document: source[:document], scope: scope, revision: revision, bindings: bindings }
        end

        def release_source(scope, focus)
          revisions = Legion::Gaia::Mind::ReleaseCheck.bindings(store: @store, scope: scope, purpose: :release_check)
          grants = Legion::Extensions::Knowledge::Helpers::ApprovedSources.current(
            agent_id: @store.agent_id, scope: scope, purpose: :release_check
          )
          candidates = grants.filter_map do |grant|
            next unless revisions.key?(grant.id)

            document = checked_document(grant.read(scope: scope))
            next unless Legion::Extensions::Agentic::Executive::GoalManagement::ReleaseCheck.valid?(
              document: document, focus: focus
            )

            { approval: revisions[grant.id], document: document }
          end
          candidates.first if candidates.one?
        end

        def checked_document(text)
          Legion::JSON.load(text) if text
        rescue Legion::JSON::ParseError => e
          # ParseError retains the complete input and parser cause. Neither may
          # cross the async logging boundary, even if the sink redacts messages.
          failure = e.class.new('Invalid release check document').tap { |error| error.set_backtrace(e.backtrace) }
          handle_exception(failure, level: :warn, operation: 'gaia.release_check.read')
          nil
        end

        def release_receipts(profile, inputs)
          focus = inputs[:proposal][:focus]
          choices = Legion::Extensions::Agentic::Executive::GoalManagement::ReleaseCheck::METHODS
          decision = profile.agenda.decide(task: 'release_review', methods: choices)
          return {} unless decision[:focus] == focus && decision.dig(:goal, :id) == inputs[:proposal][:goal_id]

          checks = Legion::Extensions::Agentic::Executive::GoalManagement::ReleaseCheck.measure(
            document: inputs[:document], focus: focus, preferred: decision[:method]
          )
          now = Time.now.to_f
          checks.each_with_object({}) do |check, rows|
            next unless verified_evidence?(check)

            id = @store.digest(parts: [inputs[:scope], 'release_review', focus, check[:observation_id], check[:method]])
            rows[id] = check.slice(:method, :success, :source).merge(inputs[:bindings]).merge(
              id: id, task: 'release_review', focus: focus, at: now
            )
          end
        end

        def active_receipts?(records, scope)
          Legion::Gaia::Mind::ReleaseCheck.eligible(
            records: records.values, store: @store, scope: scope
          ).size == records.size
        end

        def commit_measurements(context, fresh)
          context.delete(:pending_release_check)
          context[:pending] = true
          context[:goal_operation].merge!(status: fresh.empty? ? 'stale' : 'checked', at: Time.now.to_i)
          return :duplicate if fresh.empty?

          rows = context.fetch(:release_measurements, []) + fresh
          context[:release_measurements] = rows.last(Legion::Gaia::Settings::MIND_RECORD_LIMIT)
          context[:prepared].reject! { |item| item[:task] == 'release_review' && item[:focus] == fresh.first[:focus] }
          :checked
        end

        def retire_release_check(claim, lock, permitted)
          lock.synchronize do
            next unless permitted.call

            @store.finish_work(**claim.slice(:owner, :generation)) do |state|
              profile = check_profile(state, claim)
              next unless profile

              profile.context.delete(:pending_release_check)
              :stale
            end
          end
        end
      end
    end
  end
end
