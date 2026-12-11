defmodule Macus.Store.Migrations.CreateStoreInfo do
  @moduledoc false
  # Store-wide facts, such as when the one-time import of the JSON stores
  # committed.
  use Ecto.Migration

  def change do
    create table(:store_info, primary_key: false) do
      add(:key, :string, primary_key: true)
      add(:value, :string, null: false)
      timestamps(type: :utc_datetime_usec)
    end
  end
end
