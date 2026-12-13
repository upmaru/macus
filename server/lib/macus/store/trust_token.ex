defmodule Macus.Store.TrustToken do
  @moduledoc """
  An expiring single-use native enrollment token (`Macus.Proxy.Enrollment`):
  its public 16-hex `token_id`, the SHA-256 `verifier` of its secret (never
  the secret), the client name, scope (`incus` or `docker`), an optional
  bound client fingerprint, times, the redeeming certificate and its
  governed state.

  Graph (`Transitions`): `issued` → `redeemed` (redeem), `issued` →
  `revoked` (revoke), `issued` → `expired` (expire). Records are never
  deleted.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "trust_tokens" do
    field :token_id, :string
    field :verifier, :string
    field :name, :string
    field :scope, :string, default: "incus"
    field :client_fingerprint, :string
    field :created_at, :utc_datetime
    field :expires_at, :utc_datetime
    field :revoked_at, :utc_datetime
    field :redeemed_at, :utc_datetime
    field :redeemed_by, :string
    field :current_state, :string, default: "issued"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @hex64 ~r/\A[0-9a-f]{64}\z/

  @doc "A new record's changeset. A Docker token must be bound to a certificate."
  def changeset(token \\ %__MODULE__{}, attrs) do
    token
    |> cast(attrs, [
      :token_id,
      :verifier,
      :name,
      :scope,
      :client_fingerprint,
      :created_at,
      :expires_at,
      :revoked_at,
      :redeemed_at,
      :redeemed_by,
      :current_state
    ])
    |> validate_required([:token_id, :verifier, :name, :scope, :created_at, :expires_at])
    |> validate_format(:token_id, ~r/\A[0-9a-f]{16}\z/)
    |> validate_format(:verifier, @hex64)
    |> validate_format(:client_fingerprint, @hex64)
    |> validate_format(:redeemed_by, @hex64)
    |> validate_inclusion(:scope, ["incus", "docker"])
    |> validate_inclusion(:current_state, Transitions.valid_states())
    |> validate_bound()
    |> unique_constraint(:token_id)
    |> unique_constraint(:verifier)
  end

  defp validate_bound(changeset) do
    if get_field(changeset, :scope) == "docker" and
         is_nil(get_field(changeset, :client_fingerprint)),
       do: add_error(changeset, :client_fingerprint, "a docker token must be bound"),
       else: changeset
  end

  defmodule Event do
    @moduledoc "Append-only events of a trust token."
    alias Macus.Store.{Actor, TrustToken}

    use Eventful, parent: {:trust_token, TrustToken}, actor: {:actor, Actor}

    handle(:transitions, using: TrustToken.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The trust token graph."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.TrustToken

    TrustToken
    |> transition([from: "issued", to: "redeemed", via: "redeem"], fn changes ->
      transit(changes)
    end)

    TrustToken
    |> transition([from: "issued", to: "revoked", via: "revoke"], fn changes ->
      transit(changes)
    end)

    TrustToken
    |> transition([from: "issued", to: "expired", via: "expire"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(token, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(Macus.Store.TrustToken.Event, token, actor, event_name, opts)
  end
end
