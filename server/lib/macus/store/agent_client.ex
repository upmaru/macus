defmodule Macus.Store.AgentClient do
  @moduledoc """
  One issuance of an agent's credential by `macus mcp client add`: the
  client's name, whether it may make changes, and the bearer token it was
  given (`Macus.Store.BearerToken`), which holds the scopes and the expiry.
  Never the secret.

  Graph (`Transitions`): `active` → `rotated` (rotate, when a new token
  replaces it), `active` → `removed` (remove). Records are never deleted, so
  a client that got a new token has one `active` and one `rotated` record.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}
  alias Macus.Store.BearerToken

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "agent_clients" do
    field :name, :string
    field :allow_changes, :boolean
    belongs_to :bearer_token, BearerToken
    field :current_state, :string, default: "active"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "A new record's changeset."
  def changeset(client \\ %__MODULE__{}, attrs) do
    client
    |> cast(attrs, [:name, :allow_changes, :bearer_token_id])
    |> validate_required([:name, :allow_changes, :bearer_token_id])
    |> unique_constraint(:bearer_token_id)
  end

  defmodule Event do
    @moduledoc "Append-only events of an agent client."
    alias Macus.Store.{Actor, AgentClient}

    use Eventful, parent: {:agent_client, AgentClient}, actor: {:actor, Actor}

    handle(:transitions, using: AgentClient.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The agent client graph."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.AgentClient

    AgentClient
    |> transition([from: "active", to: "rotated", via: "rotate"], fn changes ->
      transit(changes)
    end)

    AgentClient
    |> transition([from: "active", to: "removed", via: "remove"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(client, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.AgentClient.Event,
          client,
          actor,
          event_name,
          opts
        )
  end
end
