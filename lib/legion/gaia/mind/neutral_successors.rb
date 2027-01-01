# frozen_string_literal: true

require 'legion/gaia/bond_registry'
require 'legion/gaia/mind/deferred_condition'
require 'legion/gaia/mind/turn_review'
require 'legion/gaia/mind/experience'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Only an already running interpretation may finish across later neutral contacts.
      # The ordinary preflight still requires the latest input in its conversation.
      module NeutralSuccessors
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        def self.relationship(identity:, **)
          registry = Legion::Gaia::BondRegistry
          return if registry.blocked?(identity:)

          # Never rebuild a missing role while verifying an old receipt.
          entry = registry.entry(identity:, recover: false)
          return unless entry

          entry.slice(:role, :bond, :since, :origin, :automatic, :observation_generation)
               .merge(partner: registry.partner?(identity:, recover: false)).freeze
        end

        private

        # The next contact can earn recognition on the same automatic entry.
        # Explicit replacement, loss of the role or a new generation disqualifies it.
        def same_relationship?(identity:, original:)
          current = Legion::Gaia::Mind::NeutralSuccessors.relationship(identity:)
          return false unless original && current
          return true if original == current
          return false unless original[:automatic] && original[:observation_generation] && original[:since]

          fields = %i[role bond origin partner]
          original.except(*fields) == current.except(*fields) &&
            original.values_at(*fields) == [:unknown, :unknown, :provisional, false] &&
            current.values_at(*fields) == [:partner, :partner, :earned, true]
        end

        def plain_interpretation?(interpretation:)
          return false unless interpretation[:status] == :interpreted

          turn = interpretation.fetch(:turn)
          turn.values_at(:signals, :preferences, :relevant_ids).all? { |items| items == [] } &&
            turn.values_at(:direction, :requested_goal_id, :work_revision, :clarification, :withdrawal, :reaction).none?
        end

        def neutral_reading(input:, interpretation:, result:)
          return unless input[:evidence_changes] == [] && result[:evidence_changes] == []
          return unless plain_interpretation?(interpretation:) && interpretation[:turn][:concepts].empty?

          { confirmed_neutral: true, empty_reading: interpretation[:empty_reading] }
        end

        def explicit_needs?(interpretation:)
          return false unless plain_interpretation?(interpretation:)

          needs = interpretation[:turn][:concepts]
          needs.any? && needs.all? do |row|
            row.values_at(:kind, :action, :source) == %w[need assert explicit] &&
              row.values_at(:ref, :approach, :review_requirement, :evidence_requirement,
                            :deliverable_requirement, :pending_source_scope).none?
          end
        end

        def commit_interpretation!(identity:, state:, input:, interpretation:, references:, **, &)
          stale = { recorded: false, reason: :stale_interpretation }
          profile, mode = interpretation_profile(state:, input:, references:)
          unless profile
            profile, retained, mode = delayed_result(state:, input:, references:, identity:, interpretation:)
          end
          return stale unless profile && interpretation_authorized?(identity:, input:, &)

          applied = stage_review!(identity:, state:, profile:, input:, interpretation:, mode:, &)
          return stale unless applied

          confirm_contact_clock!(state:, input:, profile:, applied:)
          return stale if retained && !retained.call
          return stale if block_given? && !yield

          applied
        end

        def stage_review!(identity:, state:, profile:, input:, interpretation:, mode:, **)
          token, key = input.values_at(:event_id, :interpretation_key)
          condition = interpretation[:condition]
          return record_interpretation!(state:, profile:, token:, key:, result: interpretation, mode:) unless condition

          return unless block_given? && mode == :current && state[:observations] == input[:observations]
          return unless plain_interpretation?(interpretation:)
          return unless same_relationship?(identity:, original: input[:original_bond])
          return unless condition.active?(profile:, key:, turn: interpretation[:turn])

          epoch = state[:history_epoch]
          applied = record_interpretation!(state:, profile:, token:, key:, result: interpretation, mode:)
          return unless applied[:recorded] && epoch != state[:history_epoch]
          return unless supported_needs?(profile:, token:, interpretation:)

          remember_amendment!(state:, profile:, token:, interpretation:, digest: key[:amendment_digest])
          discard_measurements!(state:, context_key: input[:scope])
          applied.merge(history_changed: true)
        end

        def remember_amendment!(state:, profile:, token:, interpretation:, digest:, **)
          return unless digest && interpretation&.dig(:condition)&.replaced?(profile:, token:)
          return unless plain_interpretation?(interpretation:)

          input = Legion::Gaia::Mind::DeferredCondition.amount_input(digest:)
          bind_input!(state:, profile:, token:, digest: input)
        end

        def bind_input!(state:, profile:, token:, digest:, **)
          row = profile.context.fetch(:last_inputs).last
          return unless row && row[:id] == token

          thread = row[:conversation]
          anchor = profile.partnership.dialogue_anchor(conversation: thread)
          row[:human_proof] = human_proof(state:, thread:, anchor:, digest:)
        end

        def delayed_profile(state:, input:, identity:, priority:, references: nil)
          return if priority && !priority.is_a?(Legion::Gaia::Mind::TurnReview::Priority)
          return unless state && state[:generation] == input[:generation]
          return unless input[:observations].is_a?(Integer) && input[:observations].between?(1, state[:observations])

          context = state[:contexts].find { |row| row[:key] == input[:scope] }
          return unless context && same_relationship?(identity:, original: input[:original_bond])

          rows = neutral_history(state:, context:, input:)
          return unless rows
          return if priority && !priority.eligible?(input:, rows:)

          profile = Legion::Gaia::Mind::Experience.new(store: @store, state:, key: context[:key], references:)
          token = input[:event_id]
          revision = interpretation_revision(state:, profile:, key: input[:interpretation_key], token:,
                                             observations: input[:observations])
          return unless revision == input[:interpretation_revision]

          [profile, rows]
        end

        def delayed_result(state:, input:, references:, identity:, interpretation:)
          priority = interpretation[:priority]
          if priority
            return unless priority.is_a?(Legion::Gaia::Mind::TurnReview::Priority)
            return unless interpretation[:status] == :interpreted && priority.approved?(turn: interpretation[:turn])
          else
            return unless explicit_needs?(interpretation:)
          end
          profile, rows = delayed_profile(state:, input:, identity:, priority:, references:)
          return unless profile

          token = input[:event_id]

          # Recheck the original evidence token and the entire interval after
          # staging. Losing authority at either end rolls back the write.
          retained = lambda do
            (priority ? priority.retained?(profile:, token:) : supported_needs?(profile:, token:, interpretation:)) &&
              same_relationship?(identity:, original: input[:original_bond]) &&
              neutral_history(state:, context: profile.context, input:) == rows
          end
          [profile, retained, priority ? :priority : :independent]
        end

        def supported_needs?(profile:, token:, interpretation:)
          facts = profile.partnership.standing_facts.count do |row|
            row[:kind] == 'need' && row[:source] == 'explicit' && row[:evidence_ids] == [token]
          end
          facts == interpretation[:turn][:concepts].size
        end

        # Observation numbers belong to the owner. Interleaved conversations share
        # that sequence but each must still have its own current dialogue anchor.
        def neutral_history(state:, context:, input:)
          turns = @turns.get
          count = state[:observations] - input[:observations] + 1
          return unless count.between?(2, turns.size)

          rows = retained_contacts(turns:, state:, context:, count:)
          return unless rows && rows.last.values_at(:input_id, :interpretation_revision) ==
                                input.values_at(:event_id, :interpretation_revision)

          latest = context[:last_inputs].to_h { |row| [row[:conversation], row[:id]] }
          return if latest[rows.last[:conversation]] == input[:event_id]

          rows if rows.uniq { |row| row[:conversation] }.all? { |row| latest[row[:conversation]] == row[:input_id] }
        end

        def retained_contacts(turns:, state:, context:, count:)
          rows = Array.new(count)
          epoch = state[:history_epoch] || state[:generation]
          turns.each do |key, turn|
            next unless key.first == state[:owner]

            index = state[:observations] - turn[:observations]
            next unless index.between?(0, count - 1)
            return false if rows[index] || turn[:key] != context[:key] || turn[:dialogue_scope] != epoch
            return false unless current_turn?(state:, turn:) && ordinary_contact?(turn:)
            return false unless index == count - 1 || turn[:confirmed_neutral]

            rows[index] = turn
          end
          rows if rows.all?
        end

        def ordinary_contact?(turn:)
          turn[:input_digest] && turn[:interpretation_revision] && turn[:signals] == [] && turn[:preferences] == [] &&
            turn.values_at(:reaction, :clarification, :withdrawal, :direction, :requested_goal_id,
                           :routing_only, :work_revision).none?
        end
      end
    end
  end
end
