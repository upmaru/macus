defmodule Macus.Store.ProjectList do
  @moduledoc """
  A list of the projects that exOS may use in Incus, as Macus signs it for the
  VM (`Macus.Store.ExOSAccess`). It is stored before it is sent.

  `revision` is its number. `generation` says which certificate Macus wants,
  and `revoked` has the fingerprints of earlier ones. None of these or
  `projects` changes after the list is stored: the database refuses it.
  `corrected_at` is the last change by hand in Incus that the VM put back
  while this list counted.

  | State | Meaning |
  | --- | --- |
  | `sent` | Stored to be sent. The VM may have it, but has not confirmed it |
  | `confirmed` | Incus has it, as the VM says |
  | `altered` | Somebody changed the rights of exOS in Incus by hand, and the VM is not `ready` with this list again |
  | `superseded` | There is a later list |

  Graph (`Transitions`): `sent` → `confirmed` (confirm), `confirmed` →
  `altered` (alter), `altered` → `confirmed` (confirm), and each of these three
  → `superseded` (supersede).
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "project_lists" do
    field :revision, :integer
    field :generation, :integer
    field :projects, {:array, :string}
    field :revoked, {:array, :string}
    field :corrected_at, :utc_datetime_usec
    field :current_state, :string, default: "sent"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of a project list."
    alias Macus.Store.{Actor, ProjectList}

    use Eventful, parent: {:project_list, ProjectList}, actor: {:actor, Actor}

    handle(:transitions, using: ProjectList.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The graph of a project list."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.ProjectList

    ProjectList
    |> transition([from: "sent", to: "confirmed", via: "confirm"], fn changes ->
      transit(changes)
    end)

    ProjectList
    |> transition([from: "confirmed", to: "altered", via: "alter"], fn changes ->
      transit(changes)
    end)

    ProjectList
    |> transition([from: "altered", to: "confirmed", via: "confirm"], fn changes ->
      transit(changes)
    end)

    ProjectList
    |> transition([from: "sent", to: "superseded", via: "supersede"], fn changes ->
      transit(changes)
    end)

    ProjectList
    |> transition([from: "confirmed", to: "superseded", via: "supersede"], fn changes ->
      transit(changes)
    end)

    ProjectList
    |> transition([from: "altered", to: "superseded", via: "supersede"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.ProjectList.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
