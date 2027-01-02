defmodule Macus.Store.Migrations.CreateEvents do
  @moduledoc false
  # One table for the events of all records (`Macus.Store.Event`), in place of one
  # for each kind of record.
  #
  # Every event is copied as it is and gets a new number. The order is that of
  # time, and never another one than an old table had, also if the clock went back.
  # Events of the same time are ordered by the table of their record.
  use Ecto.Migration

  # The table of each record, and the start of the names in its old event table.
  @records [
    {"agent_clients", "agent_client"},
    {"agent_grants", "agent_grant"},
    {"agent_image_versions", "agent_image_version"},
    {"agent_images", "agent_image"},
    {"agent_projects", "agent_project"},
    {"bearer_tokens", "bearer_token"},
    {"docker_engines", "docker_engine"},
    {"exos_baselines", "exos_baseline"},
    {"exos_certificates", "exos_certificate"},
    {"exos_hosts", "exos_host"},
    {"exos_reader_keys", "exos_reader_key"},
    {"exos_replacements", "exos_replacement"},
    {"owner_grants", "owner_grant"},
    {"project_accesses", "project_access"},
    {"project_lists", "project_list"},
    {"project_requests", "project_request"},
    {"setup_runs", "setup_run"},
    {"trust_tokens", "trust_token"},
    {"workload_routes", "workload_route"}
  ]

  def up do
    create table(:events) do
      add :record, :string, null: false
      add :record_id, :integer, null: false
      add :actor_id, references(:actors, on_delete: :restrict), null: false
      add :domain, :string, null: false
      add :name, :string, null: false
      add :metadata, :map, null: false
      timestamps type: :utc_datetime_usec
    end

    create index(:events, [:record, :record_id])
    create index(:events, [:actor_id])

    execute """
    INSERT INTO events (record, record_id, actor_id, domain, name, metadata,
      inserted_at, updated_at)
    SELECT record, record_id, actor_id, domain, name, metadata, inserted_at, updated_at
    FROM (#{Enum.map_join(@records, " UNION ALL ", &old/1)})
    ORDER BY at, record, id
    """

    # Their triggers and indexes go too.
    for {_record, old} <- @records, do: drop(table("#{old}_events"))

    for {statement, _down} <- Macus.Store.Migrations.append_only("events"), do: execute(statement)
  end

  defp old({record, old}) do
    """
    SELECT '#{record}' AS record, #{old}_id AS record_id, id, actor_id, domain, name,
      metadata, inserted_at, updated_at, max(inserted_at) OVER (ORDER BY id) AS at
    FROM #{old}_events
    """
  end
end
