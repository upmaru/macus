defmodule Macus.Store.Migrations.CreateExOSIdentity do
  @moduledoc false
  # Who this installation is for exOS (`Macus.Store.ExOSHost`) and the reader
  # keys that exOS had or is to get (`Macus.Store.ExOSReaderKey`).
  use Ecto.Migration

  import Macus.Store.Migrations.Events

  def change do
    create table(:exos_hosts) do
      add :key, :string, null: false
      add :host_id, :string, null: false
      governed()
    end

    create unique_index(:exos_hosts, [:key])
    create_events(:exos_host_events, :exos_hosts, :exos_host_id)
    fixed("exos_hosts", "key, host_id")

    create table(:exos_reader_keys) do
      add :key_id, :string, null: false
      governed()
    end

    create unique_index(:exos_reader_keys, [:key_id])

    # At most one key that exOS has, and one that it is still to get.
    create unique_index(:exos_reader_keys, [:current_state],
             where: "current_state IN ('new', 'current')"
           )

    create_events(:exos_reader_key_events, :exos_reader_keys, :exos_reader_key_id)
    fixed("exos_reader_keys", "key_id")

    for table <- ["exos_hosts", "exos_reader_keys"],
        {up, down} <- Macus.Store.Migrations.append_only(table, [:delete]) do
      execute up, down
    end
  end

  # What a row stands for never changes.
  defp fixed(table, columns) do
    execute "CREATE TRIGGER #{table}_fixed BEFORE UPDATE OF #{columns} ON #{table} " <>
              "BEGIN SELECT RAISE(ABORT, '#{table} refuses another #{columns}'); END",
            "DROP TRIGGER IF EXISTS #{table}_fixed"
  end

  defp governed do
    add :current_state, :string, null: false
    add :lock_version, :integer, null: false, default: 0
    timestamps type: :utc_datetime_usec
  end
end
