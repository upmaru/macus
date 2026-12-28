defmodule Macus.Store.Migrations.CreateWorkloadDispatches do
  @moduledoc false
  # The dispatch of each change that an agent asked exOS for
  # (`Macus.Store.WorkloadDispatches`), and each time it was sent. Both are
  # written once and never changed.
  use Ecto.Migration

  def change do
    create table(:workload_dispatches) do
      add :principal, :string, null: false
      add :target, :string, null: false
      add :key_sha256, :string, null: false
      add :operation, :string, null: false
      add :contract_version, :string, null: false
      add :dispatch_id, :string, null: false
      add :nonce, :string, null: false
      add :body_hmac, :string, null: false
      add :secret_id, :string, null: false
      timestamps type: :utc_datetime_usec, updated_at: false
    end

    create unique_index(:workload_dispatches, [:principal, :target, :key_sha256])
    create unique_index(:workload_dispatches, [:dispatch_id])

    create table(:workload_deliveries) do
      add :workload_dispatch_id, references(:workload_dispatches), null: false
      add :accepted_until, :utc_datetime_usec, null: false
      timestamps type: :utc_datetime_usec, updated_at: false
    end

    create index(:workload_deliveries, [:workload_dispatch_id])

    for table <- ["workload_dispatches", "workload_deliveries"],
        {up, down} <- Macus.Store.Migrations.append_only(table) do
      execute up, down
    end
  end
end
