defmodule Macus.Store.ProjectAccess do
  @moduledoc """
  One agent in one agent project (`Macus.Store.ProjectAccesses`), as the owner
  gave it. `principal` is the agent's, `agent:NAME`.

  | State | Meaning |
  | --- | --- |
  | `granting` | The owner gave it. exOS has not confirmed it yet |
  | `active` | exOS has confirmed it at least once |
  | `ended` | The owner took the agent out, closed the project or removed the agent |

  `ended_revision` is nil until exOS has confirmed the end. Then it is the
  revision of the owner grants without this access. If no document of exOS says
  that, for example because exOS was never asked for it, it is the number after
  the last document that Macus sent. In both cases every document that still
  had the access has a lower one, and every later one is at least as high.

  Graph (`Transitions`): `granting` → `active` (activate), `granting` and `active`
  → `ended` (end). `ended` stays as it is when exOS confirms the end (confirm).
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "project_accesses" do
    field :principal, :string
    belongs_to :agent_project, Macus.Store.AgentProject
    field :ended_revision, :integer
    field :current_state, :string, default: "granting"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of an agent's access to a project."
    alias Macus.Store.{Actor, ProjectAccess}

    use Eventful, parent: {:project_access, ProjectAccess}, actor: {:actor, Actor}

    handle(:transitions, using: ProjectAccess.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The graph of an agent's access to a project."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.ProjectAccess

    ProjectAccess
    |> transition([from: "granting", to: "active", via: "activate"], fn changes ->
      transit(changes)
    end)

    ProjectAccess
    |> transition([from: "granting", to: "ended", via: "end"], fn changes ->
      transit(changes)
    end)

    ProjectAccess
    |> transition([from: "active", to: "ended", via: "end"], fn changes ->
      transit(changes)
    end)

    ProjectAccess
    |> transition([from: "ended", to: "ended", via: "confirm"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.ProjectAccess.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
