# frozen_string_literal: true

require 'concurrent/atomic/atomic_reference'
require 'legion/extensions/agentic/defense/epistemic_vigilance'
require 'legion/extensions/mesh/helpers/preference_profile'
require 'legion/logging/helper'
require 'legion/settings'

module Legion
  module Gaia
    class Mind
      # Pin only the IDs in a conversation's opening profile. The current
      # owner snapshot must still supply every value whenever it is rendered.
      class StandingProfile
        include Legion::Logging::Helper

        def initialize(**)
          @pins = Concurrent::AtomicReference.new({}.freeze)
        end

        # Keep the same standing instructions when the human temporarily
        # overrides a preference. Only the current turn receives the exception.
        def directions(preferences:, types:, lifetime:, **)
          preferences.filter_map do |domain, preference|
            normalized = Legion::Extensions::Mesh::Helpers::PreferenceProfile.normalize_preference(
              domain: domain, value: preference[:value]
            )
            next unless normalized

            text = Legion::Extensions::Mesh::Helpers::PreferenceProfile::INSTRUCTION_MAP.dig(
              normalized[:domain].to_sym, normalized[:value].to_sym
            )
            next unless text

            preference.slice(:fact_id, :evidence_ids).merge(
              field: 'working_preference', domain: domain, text: text, advisory_type: types.fetch(domain),
              lifetime: lifetime
            )
          end
        end

        def project(store:, state:, profile:, conversation_id:, standing:, artifacts:, **)
          thread = profile.partnership.thread(conversation_id: conversation_id) if conversation_id
          facts = profile.partnership.standing_facts
          replay = replay_evidence(store: store, state: state, profile: profile, facts: facts,
                                   standing: standing, artifacts: artifacts)
          baseline = select(owner: state[:owner], context_key: profile.context[:key], thread: thread,
                            dialogue: replay[:dialogue_scope], facts: facts)
          { profile: baseline, replay: replay }
        end

        def replay_evidence(store:, state:, profile:, facts:, standing:, artifacts:, **)
          context = profile.context
          dialogue = state[:history_epoch] || state[:generation]
          choices = standing.transform_values { |row| row.slice(:value, :source) }
          identity = [store.agent_id, dialogue, context[:key], context[:work_epoch], choices]
          history = context.values_at(:preferences, :pending_removals, :suspended_removals)
          revision = store.digest(parts: [*identity, *history, context.dig(:agenda, :vetoes)])
          active = artifacts.filter_map do |goal|
            next unless goal[:status] == 'ready' && goal[:verified] && goal[:artifact]
            next if goal.values_at(:paused, :forget_pending, :revoked, :superseded, :deleted, :vetoed, :outcome).any?

            goal[:id]
          end
          priorities = Array(context.dig(:agenda, :goals)).filter_map do |row|
            row.values_at(:id, :revision) if row[:status] == 'active'
          end
          { revision: revision, dialogue_scope: dialogue, fact_ids: facts.map { |row| row[:id] },
            goal_ids: active, priorities: priorities }
        end

        def select(owner:, context_key:, thread:, dialogue:, facts:, **)
          policy = Legion::Settings[:gaia][:partner_model]
          count = policy[:max_slots]
          return [] unless count.positive?

          rows = candidates(facts: facts, limit: policy[:max_candidates])
          ids = rows.keys.first(count)
          limit = Legion::Settings[:gaia][:learning][:follow_up][:max_threads]
          if thread && limit.positive?
            ids = pin(key: [owner, context_key, thread].freeze, dialogue: dialogue, rows: rows, ids: ids, limit: limit)
          end
          ids.first(count).map { |id| rows.fetch(id) }
        end

        def clear!(owner:, context_key: nil, **)
          @pins.update do |current|
            current.reject do |(person, project, _thread), _|
              person == owner && (!context_key || project == context_key)
            end.freeze
          end
        end

        private

        def pin(key:, dialogue:, rows:, ids:, limit:)
          pinned = @pins.update do |current|
            prior = current[key]
            next current if prior && prior[:dialogue] == dialogue && prior[:ids].all? { |id| rows.key?(id) }

            selected = current.except(key)
            (selected.length - limit + 1).times { selected.shift }
            selected[key] = { dialogue: dialogue, ids: ids.freeze }.freeze
            selected.freeze
          end
          pinned.fetch(key)[:ids]
        end

        def candidates(facts:, limit:)
          # Typed settings are already resolved through Mesh. Reintroducing
          # them here as open knowledge could undo a revocation or override.
          typed = Legion::Extensions::Mesh::Helpers::PreferenceProfile::VALID_VALUES
          accepted = facts.first(limit).reject { |row| row[:kind] == 'preference' && typed.key?(row[:topic]) }
          ranked = accepted.sort_by { |row| [row[:source] == 'explicit' ? 0 : 1, -row[:evidence_ids].size, row[:id]] }
          ranked.each_with_object({}) do |row, slots|
            label = row[:source] == 'explicit' ? 'Reported' : 'Inferred'
            domain = "#{label} #{row[:kind]}"
            content = "#{row[:topic]} — #{row[:value]}"
            next unless Legion::Extensions::Agentic::Defense::EpistemicVigilance.eligible_result?(text: content)

            slots[row[:id]] = { type: :fact, source_id: row[:id], domain: domain, content: content,
                                source: row[:source], advisory_type: :partner_hint }
          end
        end
      end
    end
  end
end
