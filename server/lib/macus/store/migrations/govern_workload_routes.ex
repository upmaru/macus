defmodule Macus.Store.Migrations.GovernWorkloadRoutes do
  @moduledoc false
  # Replaces the log of route changes with one governed record and its event
  # table (`Macus.Store.WorkloadRoute`). No Macus has ever changed the route,
  # so the log is empty and the route stays `direct`. A log with changes stops
  # the migration, which then changes nothing.
  use Ecto.Migration

  import Macus.Store.Migrations.Events

  def up do
    %{rows: [[changes]]} = repo().query!("SELECT COUNT(*) FROM workload_routes")

    if changes > 0 do
      raise "workload_routes already holds route changes (#{changes}), which no Macus " <>
              "writes; the table was left as it is"
    end

    # Its triggers go too, and the next ones reuse a name.
    drop table(:workload_routes)

    create table(:workload_routes) do
      add :key, :string, null: false
      add :current_state, :string, null: false
      add :lock_version, :integer, null: false, default: 0
      timestamps type: :utc_datetime_usec
    end

    create unique_index(:workload_routes, [:key])
    create_events(:workload_route_events, :workload_routes, :workload_route_id)

    for {statement, _down} <- Macus.Store.Migrations.append_only("workload_routes", [:delete]) do
      execute statement
    end

    # A token from before a change must never be current again.
    execute """
    CREATE TRIGGER workload_routes_count BEFORE UPDATE ON workload_routes
    WHEN NEW.lock_version <> OLD.lock_version + (NEW.current_state <> OLD.current_state)
    BEGIN SELECT RAISE(ABORT, 'workload_routes counts every change once'); END
    """
  end
end
