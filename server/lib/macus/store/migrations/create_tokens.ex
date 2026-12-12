defmodule Macus.Store.Migrations.CreateTokens do
  @moduledoc false
  # Bearer credentials and native enrollment (trust) tokens, each with its
  # append-only event table. Only verifiers are stored, never secrets.
  use Ecto.Migration

  import Macus.Store.Migrations.Events

  def change do
    create table(:bearer_tokens) do
      add :token_id, :string, null: false
      add :verifier, :string, null: false
      add :principal, :string, null: false
      add :scopes, {:array, :string}, null: false
      add :created_at, :utc_datetime, null: false
      add :expires_at, :utc_datetime
      add :revoked_at, :utc_datetime
      add :last_used_at, :utc_datetime
      add :current_state, :string, null: false
      add :lock_version, :integer, null: false, default: 0
      timestamps type: :utc_datetime_usec
    end

    create unique_index(:bearer_tokens, [:token_id])
    create index(:bearer_tokens, [:current_state, :expires_at])
    create_events(:bearer_token_events, :bearer_tokens, :bearer_token_id)

    create table(:trust_tokens) do
      add :token_id, :string, null: false
      add :verifier, :string, null: false
      add :name, :string, null: false
      add :scope, :string, null: false
      add :client_fingerprint, :string
      add :created_at, :utc_datetime, null: false
      add :expires_at, :utc_datetime, null: false
      add :revoked_at, :utc_datetime
      add :redeemed_at, :utc_datetime
      add :redeemed_by, :string
      add :current_state, :string, null: false
      add :lock_version, :integer, null: false, default: 0
      timestamps type: :utc_datetime_usec
    end

    create unique_index(:trust_tokens, [:token_id])
    create unique_index(:trust_tokens, [:verifier])
    create index(:trust_tokens, [:current_state, :expires_at])
    create_events(:trust_token_events, :trust_tokens, :trust_token_id)

    for table <- ["bearer_tokens", "trust_tokens"],
        {up, down} <- Macus.Store.Migrations.append_only(table, [:delete]) do
      execute up, down
    end
  end
end
