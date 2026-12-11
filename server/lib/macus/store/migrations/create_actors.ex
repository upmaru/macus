defmodule Macus.Store.Migrations.CreateActors do
  @moduledoc false
  # Who changed a record: the Mac owner the server serves and the server
  # itself (`Macus.Store.Actor`). Actors are never deleted.
  use Ecto.Migration

  def change do
    create table(:actors) do
      add(:kind, :string, null: false)
      add(:key, :string, null: false)
      add(:display_name, :string, null: false)
      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:actors, [:key]))

    for {up, down} <- Macus.Store.Migrations.append_only("actors", [:delete]) do
      execute(up, down)
    end
  end
end
