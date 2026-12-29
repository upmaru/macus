defmodule Macus.Store.Migrations.CreateExOSReplacements do
  @moduledoc false
  # The owner's requests for another certificate while the VM has named none
  # (`Macus.Store.ExOSReplacement`).
  use Ecto.Migration

  import Macus.Store.Migrations.Events

  def change do
    create table(:exos_replacements) do
      add :generation, :integer
      add :current_state, :string, null: false
      add :lock_version, :integer, null: false, default: 0
      timestamps type: :utc_datetime_usec
    end

    create_events(:exos_replacement_events, :exos_replacements, :exos_replacement_id)

    # At most one is open.
    execute "CREATE UNIQUE INDEX exos_replacements_one ON exos_replacements " <>
              "((current_state IN ('asked', 'sent'))) WHERE current_state IN ('asked', 'sent')",
            "DROP INDEX IF EXISTS exos_replacements_one"

    for {up, down} <- Macus.Store.Migrations.append_only("exos_replacements", [:delete]) do
      execute up, down
    end
  end
end
