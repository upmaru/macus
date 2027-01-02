defmodule Macus.Access.Project do
  @moduledoc """
  An Incus project for agents (`Macus.Access.Projects`).

  The owner named it, or Macus makes it for a repository or a folder. Then it has
  an `address` as `Macus.Access.Source` reads it, and `folder_of` has the name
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

  While it is `opening`, `step` says what is there already, and so which documents
  may have its name (`Macus.Access.Opening`):

  | `step` | What is there | Who names it |
  | --- | --- | --- |
  | nil | Nothing that Macus knows of | Nobody |
  | `made` | The project in Incus | The list for the certificate of exOS |
  | `covered` | The certificate covers it too | The baseline and the owner grants too |

  Graph (`Transitions`): `opening` → `active` (activate), `opening` → `removed`
  (cancel), `active` → `removed` (remove), and `removed` → `opening` (open) for
  the same address. `opening` stays with each step (make, cover), and `active` when
  it gets another address (move). A name that the owner gives again to a project of
  their own is a new record. One that Macus never made can get another name when it
  is opened again.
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
    field :step, :string
    field :current_state, :string, default: "active"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Records the transitions of an agent project in `Macus.Store.Event`."
    use Eventful, recorder: Macus.Store.Event

    handle(:transitions, using: Transitions)
  end

  defmodule Transitions do
    @moduledoc "The agent project graph."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Access.Project

    Project
    |> transition([from: "opening", to: "opening", via: "make"], fn changes ->
      transit(changes)
    end)

    Project
    |> transition([from: "opening", to: "opening", via: "cover"], fn changes ->
      transit(changes)
    end)

    Project
    |> transition([from: "opening", to: "active", via: "activate"], fn changes ->
      transit(changes)
    end)

    Project
    |> transition([from: "opening", to: "removed", via: "cancel"], fn changes ->
      transit(changes)
    end)

    Project
    |> transition([from: "active", to: "removed", via: "remove"], fn changes ->
      transit(changes)
    end)

    Project
    |> transition([from: "active", to: "active", via: "move"], fn changes ->
      transit(changes)
    end)

    Project
    |> transition([from: "removed", to: "opening", via: "open"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Access.Project.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
