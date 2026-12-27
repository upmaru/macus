defmodule Macus.Store.BearerToken do
  @moduledoc """
  A Macus bearer credential (`Macus.Auth.Token`): its public 16-hex
  `token_id`, the SHA-256 `verifier` of its secret (never the secret), the
  principal, scopes, times and its governed state. `route_count` is the
  number of route changes when it was issued (`Macus.Store.WorkloadRoutes`),
  nil when that is not known.

  Graph (`Transitions`): `active` → `revoked` (revoke), `active` → `expired`
  (expire). Records are never deleted.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "bearer_tokens" do
    field :token_id, :string
    field :verifier, :string
    field :principal, :string
    field :scopes, {:array, :string}
    field :created_at, :utc_datetime
    field :expires_at, :utc_datetime
    field :revoked_at, :utc_datetime
    field :last_used_at, :utc_datetime
    field :route_count, :integer
    field :current_state, :string, default: "active"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "A new record's changeset."
  def changeset(token \\ %__MODULE__{}, attrs) do
    token
    |> cast(attrs, [
      :token_id,
      :verifier,
      :principal,
      :scopes,
      :created_at,
      :expires_at,
      :revoked_at,
      :route_count,
      :current_state
    ])
    |> validate_required([:token_id, :verifier, :principal, :scopes, :created_at])
    |> validate_format(:token_id, ~r/\A[0-9a-f]{16}\z/)
    |> validate_format(:verifier, ~r/\A[0-9a-f]{64}\z/)
    |> validate_inclusion(:current_state, Transitions.valid_states())
    |> unique_constraint(:token_id)
  end

  defmodule Event do
    @moduledoc "Append-only events of a bearer token."
    alias Macus.Store.{Actor, BearerToken}

    use Eventful, parent: {:bearer_token, BearerToken}, actor: {:actor, Actor}

    handle(:transitions, using: BearerToken.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The bearer token graph."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.BearerToken

    BearerToken
    |> transition([from: "active", to: "revoked", via: "revoke"], fn changes ->
      transit(changes)
    end)

    BearerToken
    |> transition([from: "active", to: "expired", via: "expire"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(token, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.BearerToken.Event,
          token,
          actor,
          event_name,
          opts
        )
  end
end
