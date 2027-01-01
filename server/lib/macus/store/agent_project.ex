defmodule Macus.Store.AgentProject do
  @moduledoc """
  An Incus project for agents (`Macus.Store.AgentProjects`).

  The owner named it, or Macus makes it for a repository or a folder. Then it has
  an `address` as `Macus.ExOS.RepoAddress` reads it, and `folder_of` has the name
  of the agent whose folder it is. The address is a claim of an agent, so nothing
  prints it.

  `id` is the number of the project, which no other one ever gets. `revision`
  counts what the owner agrees to: that it is opened, also again, or closed, its
  address, and which agents are in it. Nothing else changes it. The two together
  say which project in which condition the owner saw.

  | State | Meaning |
  | --- | --- |
  | `opening` | The owner agreed, and Macus still has to make it. No agent can use it |
  | `active` | It is open to the agents that the owner gave it to |
  | `removed` | It is closed |

  Graph (`Transitions`): `opening` → `active` (activate), `opening` → `removed`
  (cancel), `active` → `removed` (remove), and `removed` → `opening` (open) for
  the same address. `active` stays when it gets another address (move). A name
  that the owner gives again to a project of their own is a new record.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "agent_projects" do
    field :name, :string
    field :address, :string, redact: true
    field :folder_of, :string
    field :revision, :integer, default: 1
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
    |> transition([from: "opening", to: "active", via: "activate"], fn changes ->
      transit(changes)
    end)

    AgentProject
    |> transition([from: "opening", to: "removed", via: "cancel"], fn changes ->
      transit(changes)
    end)

    AgentProject
    |> transition([from: "active", to: "removed", via: "remove"], fn changes ->
      transit(changes)
    end)

    AgentProject
    |> transition([from: "active", to: "active", via: "move"], fn changes ->
      transit(changes)
    end)

    AgentProject
    |> transition([from: "removed", to: "opening", via: "open"], fn changes ->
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
