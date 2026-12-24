# frozen_string_literal: true

require 'legion/gaia/settings'
require 'legion/logging/helper'

module Legion
  module Gaia
    class Mind
      # Each typed setting belongs to one version of an explicit human claim.
      # Evidence may be compacted without making that derivative independent.
      module Withdrawal
        include Legion::Logging::Helper

        def visible_preferences(**)
          entries = @context[:preferences]
          return entries unless withdrawal_pending?

          paused = knowledge.values_at(:facts, :hypotheses).flatten.select do |row|
            row[:kind] == 'preference' && held?(row[:id])
          end
          entries.reject { |entry| paused.any? { |row| derivative?(entry, row) } }
        end

        private

        def withdrawal_pending?
          @context[:pending_removals]&.any? || @context[:suspended_removals]&.any?
        end

        # A new assertion can arrive without an explicit reference to a
        # paused item. Keep the original target addressable for confirmation.
        def held_knowledge_ids
          ids = @context.fetch(:pending_removals, []) + @context.fetch(:suspended_removals, [])
          return ids if ids.empty? || !@context[:pursuit]

          needs = initiative.goals.filter_map { |goal| goal[:need_id] if ids.include?(goal[:id]) }
          ids | needs
        end

        def connect_preferences!(token)
          fresh = @context[:preferences].select { |item| item[:id] == token && item[:operation] == 'set' }
          return if fresh.empty?

          snapshot = knowledge
          episode = snapshot[:episodes].find { |event| event[:id] == token }
          return unless episode

          rows = snapshot.values_at(:facts, :hypotheses).flatten.select do |row|
            row[:kind] == 'preference' && row[:source] == 'explicit' && episode[:fact_ids].include?(row[:id])
          end
          fresh.each do |item|
            candidates = rows.select { |row| row.values_at(:topic, :value) == item.values_at(:domain, :value) }
            item[:fact_id] = candidates.first[:id] if candidates.one?
          end
        end

        def derivative?(entry, candidate)
          return false unless entry[:domain] == candidate[:topic] && entry[:operation] == 'set'
          return entry[:fact_id] == candidate[:id] if entry[:fact_id]

          # Pre-link snapshots can still prove a repeated assertion through
          # the exact episode even when only one vote per thread survives.
          return true if candidate[:evidence_ids].include?(entry[:id])
          return false unless entry[:value] == candidate[:value]

          knowledge[:episodes].any? { |row| row[:id] == entry[:id] && row[:fact_ids].include?(candidate[:id]) }
        end

        def retire_preference(candidate)
          return unless candidate[:kind] == 'preference'

          @context[:preferences].reject! { |row| derivative?(row, candidate) }
        end

        def valid_holds?
          rows = @context.fetch(:pending_removals, [])
          suspended = @context.fetch(:suspended_removals, [])
          return false unless rows.is_a?(Array) && suspended.is_a?(Array)

          holds = rows + suspended
          holds.size <= Legion::Gaia::Settings::MIND_RECORD_LIMIT && holds.uniq == holds &&
            holds.all? { |id| digest?(id) }
        end

        def held?(id)
          Array(@context[:pending_removals]).include?(id) || suspended?(id)
        end

        def suspended?(id)
          Array(@context[:suspended_removals]).include?(id)
        end

        def release_hold!(id)
          @context[:pending_removals]&.delete(id)
          @context[:suspended_removals]&.delete(id)
        end

        def process_removals(turn, minimum)
          forget, keep = Array(turn[:concepts]).partition { |item| item[:action] == 'forget' }
          forget.each do |item|
            next unless item[:ref] && item[:source] == 'explicit' && item[:confidence] >= minimum
            next unless current_target?(item)

            suspend!(item[:ref]) unless held?(item[:ref])
            turn[:withdrawal] = true
            turn[:hold_capacity] = true if suspended?(item[:ref])
          end
          keep.reject { |item| held?(item[:ref]) }
        end

        def current_target?(item)
          return initiative.goals.any? { |row| row[:id] == item[:ref] } if item[:kind] == 'goal'

          find_concept(item[:ref])&.fetch(:kind) == item[:kind]
        end

        def suspend!(id)
          pending = @context[:pending_removals] ||= []
          limit = Legion::Settings[:gaia][:learning][:context][:pending_removals]
          if pending.size < limit
            pending << id
          else
            # A live claim or goal can be suspended even when the
            # confirmation queue has no room to accept another request.
            (@context[:suspended_removals] ||= []) << id
          end
        end
      end
    end
  end
end
