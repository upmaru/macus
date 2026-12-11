defmodule Macus.Store.Migrations.CreateDockerAndSetup do
  @moduledoc false
  # The Docker engine's state (formerly server/docker.json) and imported
  # setup runs, each with its append-only event table.
  use Ecto.Migration

  import Macus.Store.Migrations.Events

  def change do
    create table(:docker_engines) do
      add :key, :string, null: false
      add :enabled, :boolean, null: false, default: false
      add :project, :string
      add :instance, :string
      add :catalog_id, :string
      add :fingerprint, :string
      add :compose_default_native, :boolean
      add :compose_placements, :map
      add :forward_ports, :boolean
      add :current_state, :string, null: false
      add :lock_version, :integer, null: false, default: 0
      timestamps type: :utc_datetime_usec
    end

    create unique_index(:docker_engines, [:key])
    create_events(:docker_engine_events, :docker_engines, :docker_engine_id)

    create table(:setup_runs) do
      add :run_id, :string, null: false
      add :started_at, :utc_datetime
      add :finished_at, :utc_datetime
      add :last_step, :string
      add :current_state, :string, null: false
      add :lock_version, :integer, null: false, default: 0
      timestamps type: :utc_datetime_usec
    end

    create unique_index(:setup_runs, [:run_id])
    create_events(:setup_run_events, :setup_runs, :setup_run_id)

    for table <- ["docker_engines", "setup_runs"],
        {up, down} <- Macus.Store.Migrations.append_only(table, [:delete]) do
      execute up, down
    end
  end
end
