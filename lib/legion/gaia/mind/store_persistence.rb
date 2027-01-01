# frozen_string_literal: true

module Legion
  module Gaia
    class Mind
      # Bind WorkRepository's optimistic snapshot write to this Store's
      # selected SQLite handle. The unqualified relation can otherwise select
      # another live connection with the same model class.
      module StorePersistence
        private

        def persist_state!(state:, row:, owner:, skip_unchanged: false, **)
          snapshot = encode_snapshot(state: state, owner: owner)
          values = {
            snapshot: snapshot,
            pending: state[:contexts].any? { |context| context[:pending] },
            work_due: state[:contexts].filter_map { |context| context[:work_due] }.min
          }
          return if skip_unchanged && row && values.all? { |key, value| row[key] == value }

          values[:updated_at] = Time.now.to_i
          minds = @minds.on(database: @db)
          return minds.insert(values.merge(agent_key: @agent_key, owner_key: owner)) unless row

          wrote = minds.where(agent_key: @agent_key, blocked: false, owner_key: owner, revision: row[:revision])
                       .update(values.merge(revision: row[:revision] + 1))
          raise IOError, 'concurrent GAIA state change' unless wrote == 1
        end
      end
    end
  end
end
