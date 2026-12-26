# frozen_string_literal: true

require 'legion/extensions/agentic/defense/epistemic_vigilance'
require 'legion/extensions/mesh/helpers/preference_profile'
require 'legion/logging/helper'
require 'legion/settings'

module Legion
  module Gaia
    class Mind
      # Each relationship has one profile across conversations and projects.
      # Rebuild it from the authoritative standing records on each read.
      class StandingProfile
        include Legion::Logging::Helper
        extend Legion::Logging::Helper

        def initialize(turns: nil, **)
          @turns = turns
        end

        # An interpretation that finishes after dispatch can add a fact or
        # suggest a check. Revalidate only an already selected profile and
        # preserve every original fact ID. A visible greeting still needs
        # its own exact delivery and current-prompt checks.
        def self.pending_context(context:, previous: nil, **)
          return unless context[:deferred] && context[:replay]

          items = Array(context[:items])
          return pending_need(context: context, items: items) if context[:reused_need_id]

          return unless items.all? do |item|
            item[:kind] == 'onboarding' || (previous && item[:kind] == 'clarification')
          end

          replay = context[:replay]
          directions = context[:directives]
          if previous
            before = previous.fetch(:replay).fetch(:fact_ids)
            return unless (before - replay.fetch(:fact_ids)).empty?

            directions = directions.reject { |item| item[:field] == 'turn_direction' }
          end
          return unless directions.all? do |item|
            item[:lifetime] == :profile && item[:field] == 'working_preference' &&
            context[:recommendations][item[:domain]] == item[:text]
          end

          # The recommendation and its rendered slot already bind the exact
          # standing text. A new check may take its duplicate directive slot.
          # The deferred digest binds the admitted domain even if this job
          # subsequently identifies a task in multiline prose.
          context.except(:revision, :items, :directives, :task).merge(replay: replay.except(:fact_ids))
        end

        # Completion can add a mention. Retain every other field in the
        # digest, including the exact item, its evidence and all replay IDs.
        def self.pending_need(context:, items:)
          id = context[:reused_need_id]
          return unless items.one? && items.first.values_at(:kind, :fact_id) == ['fact', id]
          return unless context[:replay].fetch(:fact_ids).include?(id)

          context.except(:revision)
        end
        private_class_method :pending_need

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

        # Capture IDs and typed choices before admission. A later candidate
        # must also survive the live owner and withdrawal checks.
        def before_contact(store:, state:, **)
          partner = standing_partner(store: store, state: state)
          return { facts: [], choices: {} } unless partner

          entries = replay_preferences(state:, entries: permanent_choices(partner:))
          choices = entries.to_h { |entry| [entry[:domain], entry] }
          { facts: partner.standing_facts.map { |entry| entry[:id] }, choices: choices }
        end

        # An inferred observation can help answer a question without replacing
        # a useful check. Preserve established priorities and measured methods.
        def covered_question?(decision:, turn:, items:, suggestion:, recall:, **)
          return false unless decision[:reason] == :current_request && !decision[:goal] && !decision[:method]
          return false if Array(decision[:method_evidence_ids]).any?
          return false unless suggestion || selected_need?(turn:, items:, recall:)

          signals = Array(turn[:signals]).select do |signal|
            signal[:domain] == decision[:task] && signal[:focus] == decision[:focus]
          end
          signals.any? && signals.all? { |row| row[:kind] == 'question' }
        end

        # Language grounds a suggested check on the current human statement.
        # A linked prior must still be eligible when the answer is rendered.
        # No suggestion becomes a fact, goal, authorization or repeatable note.
        def direction(turn:, sources:, **)
          row = turn&.dig(:direction)
          return unless row.is_a?(Hash) && row[:check].is_a?(String)
          return if turn[:withdrawal] || turn[:clarification] || turn[:reaction]

          ref = row[:ref]
          return if ref && !sources[:fact_ids].include?(ref) && !sources[:goal_ids].include?(ref)

          pieces = row.values_at(:check, :countercheck).compact.uniq
          limit = Legion::Settings[:extensions][:agentic][:language][:partner][:max_evidence_bytes]
          return unless pieces.all? do |text|
            Legion::Extensions::Agentic::Defense::EpistemicVigilance.safe_label?(text: text, max_bytes: limit)
          end

          # Recheck the entire approved suggestion against the current
          # transient byte budget, including the one separating newline.
          text = pieces.join("\n")
          return if text.bytesize > limit

          { field: 'turn_direction', text: text, advisory_type: :partner_hint, lifetime: :turn,
            replayable: false, temporary: true }
        end

        def project(store:, state:, profile:, conversation_id:, exchange_id:, turn:, seeds:, artifacts:,
                    retry_scope: nil, **)
          partner = standing_partner(store: store, state: state)
          inputs = permanent_choices(partner: partner)
          mesh = Legion::Extensions::Mesh::Helpers::PreferenceProfile
          standing = mesh.for_turn(seeds: seeds, entries: inputs).fetch(:preferences)
          event = turn&.dig(:input_id)
          event ||= store.digest(parts: ['input', conversation_id, exchange_id]) if conversation_id && exchange_id
          snapshot = turn&.dig(:bond)
          if !turn && retry_scope&.dig(:same_turn) == true
            delivered = Legion::Gaia::ResponseAttribution.delivered_preferences(
              **retry_scope.slice(:identity, :context_key), conversation_id:, exchange_id:,
                                                            dialogue_scope: state[:history_epoch] || state[:generation]
            )
          end
          approved = approved_choices(standing:, snapshot:, event:, delivered:)
          facts = partner ? partner.standing_facts : []
          available = facts.select do |row|
            snapshot ? snapshot[:facts].include?(row[:id]) : !row[:evidence_ids].include?(event)
          end
          global = profile.context[:key] == Legion::Gaia::Mind::Experience::GLOBAL
          scoped = global ? facts : profile.partnership.standing_facts
          effective = global ? standing : profile.preferences(seeds: seeds)
          replay = replay_evidence(store:, state:, profile:, facts: scoped, standing: effective, artifacts:)
          result = { profile: select(facts: available), replay: replay, standing: approved }
          result[:reused_need_id] = turn[:reused_need_id] if turn&.dig(:reused_need_id)
          result
        end

        def replay_evidence(store:, state:, profile:, facts:, standing:, artifacts:, **)
          context = profile.context
          dialogue = state[:history_epoch] || state[:generation]
          choices = standing.sort.to_h.transform_values { |row| row.slice(:value, :source) }
          identity = [store.agent_id, dialogue, context[:key], context[:work_epoch], choices]
          history = context.values_at(:preferences, :pending_removals, :suspended_removals)
          if context[:key] == Legion::Gaia::Mind::Experience::GLOBAL
            history[0] = replay_preferences(state:, entries: history.first)
          end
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

        # Material standing evidence determines ordering. Conversation,
        # project and recent mention counts do not compete for profile slots.
        def select(facts:, **)
          policy = Legion::Settings[:gaia][:partner_model]
          count = policy[:max_slots]
          return [] unless count.positive?

          candidates(facts: facts, limit: policy[:max_candidates]).values.first(count)
        end

        private

        # Memory applies the configured confidence policy before recall.
        # Require the same explicit need and evidence in the selected context.
        def selected_need?(turn:, items:, recall:)
          references = Array(turn[:relevant_ids])
          recall.any? do |row|
            next false unless row[:source] == 'explicit' && row[:kind] == 'need' && references.include?(row[:id])
            next false if Array(row[:evidence_ids]).empty?

            items.any? do |item|
              item[:kind] == 'fact' && item[:fact_id] == row[:id] && item[:source_ids] == row[:evidence_ids]
            end
          end
        end

        def approved_choices(standing:, snapshot:, event:, delivered:)
          # Repeating a preference moves its receipt to the end of the
          # journal. Keep equal-ranked profile slots in Mesh's domain order.
          domains = Legion::Extensions::Mesh::Helpers::PreferenceProfile::VALID_VALUES.keys
          standing.slice(*domains).select do |domain, entry|
            next false if entry[:scope] && entry[:scope] != 'standing'
            next snapshot[:choices].dig(domain, :value) == entry[:value] if snapshot && entry[:scope] == 'standing'

            !event || entry[:id] != event || delivered&.include?([domain, event])
          end
        end

        # Restating a choice moves its receipt to the end of the journal.
        # Carry the earlier ID only in the bounded turn cache, only while the
        # exact choice and its fact link match. A change back starts a new ID.
        def replay_preferences(state:, entries:)
          return entries unless @turns && entries.any?

          prior = entries.to_h { |entry| [entry[:id], nil] }
          dialogue = state[:history_epoch] || state[:generation]
          @turns.get.each do |(owner, _), turn|
            next unless prior.key?(turn[:input_id])
            next unless owner == state[:owner] && turn[:generation] == state[:generation]
            next unless turn[:key] == Legion::Gaia::Mind::Experience::GLOBAL
            next unless turn[:dialogue_scope] == dialogue

            prior[turn[:input_id]] = turn.dig(:bond, :choices)
          end
          choices = entries.map do |entry|
            earlier = prior.dig(entry[:id], entry[:domain])
            earlier && earlier.except(:id) == entry.except(:id) ? earlier : entry
          end
          choices.sort_by { |entry| [entry[:domain], entry[:task].to_s] }
        end

        def standing_partner(store:, state:)
          context = state[:contexts].find { |row| row[:key] == Legion::Gaia::Mind::Experience::GLOBAL }
          Legion::Gaia::Mind::Partnership.new(store: store, state: state, context: context) if context
        end

        def permanent_choices(partner:)
          return [] unless partner

          partner.visible_preferences.select { |entry| entry[:scope] == 'standing' && !entry[:task] }
        end

        def candidates(facts:, limit:)
          # Typed settings are already resolved through Mesh. Reintroducing
          # them here as open knowledge could undo a revocation or override.
          typed = Legion::Extensions::Mesh::Helpers::PreferenceProfile::VALID_VALUES
          accepted = facts.select do |row|
            row[:scope] == 'standing' && (row[:kind] == 'interest' ||
              (row[:kind] == 'preference' && !typed.key?(row[:topic])))
          end
          ranked = accepted.sort_by { |row| [row[:source] == 'explicit' ? 0 : 1, row[:id]] }
          ranked.first(limit).each_with_object({}) do |row, slots|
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
