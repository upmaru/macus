defmodule Macus.Store.Migrations.Events do
  @moduledoc """
  The eventful event-table shape with SQLite types, for the migrations before
  `Macus.Store.Migrations.CreateEvents`, which puts all events in one table.
  Do not use it in a new one.

  `create_events(table, parent_table, parent_key)` creates `table` with the
  columns an `Eventful` event schema writes (`parent_key`, `actor_id`,
  `domain`, `name`, `metadata` as JSON and microsecond timestamps), foreign
  keys that restrict deletion, indexes on the parent and actor, and
  triggers that refuse every `UPDATE` and `DELETE`, so the table is
  append-only in the database itself.
  """

  import Ecto.Migration

  @doc "Creates an append-only event table for `parent_table`."
  def create_events(table, parent_table, parent_key) do
    create table(table) do
      add parent_key, references(parent_table, on_delete: :restrict), null: false
      add :actor_id, references(:actors, on_delete: :restrict), null: false
      add :domain, :string, null: false
      add :name, :string, null: false
      add :metadata, :map, null: false
      timestamps type: :utc_datetime_usec
    end

    create index(table, [parent_key])
    create index(table, [:actor_id])

    for {up, down} <- Macus.Store.Migrations.append_only(Atom.to_string(table)) do
      execute up, down
    end
  end
end
