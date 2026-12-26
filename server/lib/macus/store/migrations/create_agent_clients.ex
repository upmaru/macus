defmodule Macus.Store.Migrations.CreateAgentClients do
  @moduledoc false
  # The owner's agent clients (`macus mcp client`), each naming the bearer
  # token it was issued with. A new token for a client is a new record.
  use Ecto.Migration

  import Macus.Store.Migrations.Events

  def change do
    create table(:agent_clients) do
      add :name, :string, null: false
      add :allow_changes, :boolean, null: false
      add :bearer_token_id, references(:bearer_tokens, on_delete: :restrict), null: false
      add :current_state, :string, null: false
      add :lock_version, :integer, null: false, default: 0
      timestamps type: :utc_datetime_usec
    end

    create unique_index(:agent_clients, [:bearer_token_id])
    create index(:agent_clients, [:name, :current_state])
    create_events(:agent_client_events, :agent_clients, :agent_client_id)

    for {up, down} <- Macus.Store.Migrations.append_only("agent_clients", [:delete]) do
      execute up, down
    end
  end
end
