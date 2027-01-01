# frozen_string_literal: true

# Private coordination state belongs to the local database. It is deliberately
# outside the knowledge, embedding, full-text and mesh publication pipelines.
Sequel.migration do
  change do
    create_table(:gaia_installation) do
      Integer :slot, primary_key: true
      String :agent_id, null: false
    end

    create_table(:gaia_minds) do
      String :agent_key, null: false
      String :owner_key, null: false
      Integer :revision, null: false, default: 0
      String :snapshot, text: true, null: false
      TrueClass :pending, null: false, default: false
      TrueClass :blocked, null: false, default: false
      Integer :updated_at, null: false
      primary_key %i[agent_key owner_key]
      index %i[agent_key pending updated_at]
    end

    create_table(:gaia_observations) do
      String :agent_key, null: false
      String :owner_key, null: false
      String :event_key, null: false
      primary_key %i[agent_key owner_key event_key]
    end
  end
end
