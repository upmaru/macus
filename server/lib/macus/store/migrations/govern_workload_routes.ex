defmodule Macus.Store.Migrations.GovernWorkloadRoutes do
  @moduledoc false
  # Replaces the log of route changes with one governed record and its event
  # table (`Macus.Store.WorkloadRoute`). A log without changes leaves no
  # record, so the route stays `direct`. A log with changes keeps its route,
  # its count (now `lock_version`) and its history.
  use Ecto.Migration

  import Macus.Store.Migrations.Events

  def up do
    rename table(:workload_routes), to: table(:workload_route_log)

    create table(:workload_routes) do
      add :key, :string, null: false
      add :current_state, :string, null: false
      add :lock_version, :integer, null: false, default: 0
      timestamps type: :utc_datetime_usec
    end

    create unique_index(:workload_routes, [:key])
    create_events(:workload_route_events, :workload_routes, :workload_route_id)

    execute """
    INSERT INTO workload_routes (key, current_state, lock_version, inserted_at, updated_at)
    SELECT 'agents', (SELECT route FROM workload_route_log ORDER BY id DESC LIMIT 1),
      COUNT(*), MIN(inserted_at), MAX(inserted_at)
    FROM workload_route_log HAVING COUNT(*) > 0
    """

    execute """
    INSERT INTO workload_route_events
      (workload_route_id, actor_id, domain, name, metadata, inserted_at, updated_at)
    SELECT (SELECT id FROM workload_routes), actor_id, 'transitions', name,
      json_object('changes', json_object('current_state',
        json_object('from', previous, 'to', route)), 'parameters', json_object()),
      inserted_at, inserted_at
    FROM (
      SELECT * FROM (SELECT 0 AS id, actor_id, 'create' AS name, NULL AS previous,
        'direct' AS route, inserted_at FROM workload_route_log ORDER BY id LIMIT 1)
      UNION ALL
      SELECT id, actor_id, CASE route WHEN 'exos' THEN 'switch' ELSE 'roll_back' END,
        CASE route WHEN 'exos' THEN 'direct' ELSE 'exos' END, route, inserted_at
      FROM workload_route_log
    ) ORDER BY id
    """

    # Drops the log's triggers too, whose names the next ones reuse.
    drop table(:workload_route_log)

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
