defmodule Macus.Store.Migrations.CreateWorkloadRoutes do
  @moduledoc false
  # The route changes of agent requests (`Macus.Store.WorkloadRoutes`), and
  # for each bearer token how many there were when it was issued. Tokens
  # issued before this migration keep no number.
  use Ecto.Migration

  def change do
    create table(:workload_routes) do
      add :route, :string, null: false
      add :actor_id, references(:actors, on_delete: :restrict), null: false
      timestamps type: :utc_datetime_usec, updated_at: false
    end

    for {up, down} <- Macus.Store.Migrations.append_only("workload_routes") do
      execute up, down
    end

    alter table(:bearer_tokens) do
      add :route_count, :integer
    end
  end
end
