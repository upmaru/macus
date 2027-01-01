defmodule Macus.Access.Request do
  @moduledoc """
  What an agent asked the owner for: the project of a repository or a folder
  (`Macus.Access.Requests`).

  `address` and `folder_of` are as in `Macus.Access.Project`, and a claim of
  the agent. Nothing prints them. `kind` is `open`, or `join` if the project of
  that address is open for another agent. `agent_project_id` is its record, if
  there is one. Both can change while the request waits, and `revision` counts
  each such change and each new revision of that project. So an answer names the
  revision that the owner saw.

  Graph (`Transitions`): `waiting` → `approved` (approve), `denied` (deny),
  `expired` (expire) or `withdrawn` (withdraw, when the agent cannot ask for
  changes any more or has the project already).
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "project_requests" do
    field :principal, :string
    field :address, :string, redact: true
    field :folder_of, :string
    field :kind, :string
    belongs_to :agent_project, Macus.Access.Project
    field :revision, :integer, default: 1
    field :expires_at, :utc_datetime_usec
    field :current_state, :string, default: "waiting"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of a request for a project."
    alias Macus.Access.Request
    alias Macus.Store.Actor

    use Eventful, parent: {:project_request, Request}, actor: {:actor, Actor}

    handle(:transitions, using: Request.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The graph of a request for a project."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Access.Request

    Request
    |> transition([from: "waiting", to: "approved", via: "approve"], fn changes ->
      transit(changes)
    end)

    Request
    |> transition([from: "waiting", to: "denied", via: "deny"], fn changes ->
      transit(changes)
    end)

    Request
    |> transition([from: "waiting", to: "expired", via: "expire"], fn changes ->
      transit(changes)
    end)

    Request
    |> transition([from: "waiting", to: "withdrawn", via: "withdraw"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Access.Request.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
