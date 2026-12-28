defmodule Macus.Store.AgentProject do
  @moduledoc """
  An Incus project that agents may use through exOS
  (`Macus.Store.AgentProjects`), as the owner named it.

  Graph (`Transitions`): `active` → `removed` (remove). A name that the owner
  gives again is a new record.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "agent_projects" do
    field :name, :string
    field :current_state, :string, default: "active"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of an agent project."
    alias Macus.Store.{Actor, AgentProject}

    use Eventful, parent: {:agent_project, AgentProject}, actor: {:actor, Actor}

    handle(:transitions, using: AgentProject.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The agent project graph."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.AgentProject

    AgentProject
    |> transition([from: "active", to: "removed", via: "remove"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.AgentProject.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
