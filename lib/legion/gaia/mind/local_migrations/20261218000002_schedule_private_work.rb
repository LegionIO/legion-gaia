# frozen_string_literal: true

# Separate from the short deterministic preparation queue. NULL is dormant.
# No human identifier, work item or prompt is copied out of the private mind.
Sequel.migration do
  change do
    alter_table(:gaia_minds) do
      add_column :work_due, Integer
      add_index %i[agent_key blocked work_due]
    end
  end
end
