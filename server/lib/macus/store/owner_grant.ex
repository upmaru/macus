defmodule Macus.Store.OwnerGrant do
  @moduledoc """
  One owner grants document, by its revision and digest
  (`Macus.Store.OwnerGrants`). `from_macus` says whether Macus sent it. Anything
  else that exOS shows was written by somebody else, or is no document at all:
  then the revision is 0 and there is no digest.

  | State | Meaning |
  | --- | --- |
  | `sent` | Macus waits for the answer. It is stored before it is sent |
  | `active` | exOS has it now, as far as Macus knows. At most one |
  | `replaced` | exOS had it, and something else since |
  | `refused` | exOS did not take it, or it never left this Mac |
  | `unanswered` | The answer was lost, and it can still arrive |
  | `superseded` | The answer was lost, and exOS has a later one since |

  Graph (`Transitions`): `sent` → `active` (activate), `refused` (refuse) or
  `unanswered` (lose). `unanswered` → `active` (activate) or `superseded`
  (supersede). `active` → `replaced` (replace). What Macus did not send begins as
  `active`.

  exOS can have any of them again, for example from a backup. So `replaced`,
  `refused` and `superseded` → `active` (activate) too.

  `approvers` are the projects for which an approver entry in exactly this
  document is from Macus (`Macus.ExOS.OwnerGrants.with_owner/5`). `names` is what
  `Macus.ExOS.OwnerGrants.names/3` found in it when it last became `active`, and
  nil before that.

  Events from before `Macus.Store.Migrations.CreateOwnerGrants` have the names of
  states from then: `activated` and `present` are `active` now.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "owner_grants" do
    field :revision, :integer
    field :digest, :string
    field :from_macus, :boolean
    field :approvers, {:array, :string}, default: []
    field :names, :map
    field :current_state, :string
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of an owner grants document."
    alias Macus.Store.{Actor, OwnerGrant}

    use Eventful, parent: {:owner_grant, OwnerGrant}, actor: {:actor, Actor}

    handle(:transitions, using: OwnerGrant.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The graph of an owner grants document."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.OwnerGrant

    OwnerGrant
    |> transition([from: "sent", to: "active", via: "activate"], fn changes ->
      transit(changes)
    end)

    OwnerGrant
    |> transition([from: "sent", to: "refused", via: "refuse"], fn changes ->
      transit(changes)
    end)

    OwnerGrant
    |> transition([from: "sent", to: "unanswered", via: "lose"], fn changes ->
      transit(changes)
    end)

    OwnerGrant
    |> transition([from: "unanswered", to: "active", via: "activate"], fn changes ->
      transit(changes)
    end)

    OwnerGrant
    |> transition([from: "unanswered", to: "superseded", via: "supersede"], fn changes ->
      transit(changes)
    end)

    OwnerGrant
    |> transition([from: "active", to: "replaced", via: "replace"], fn changes ->
      transit(changes)
    end)

    OwnerGrant
    |> transition([from: "replaced", to: "active", via: "activate"], fn changes ->
      transit(changes)
    end)

    OwnerGrant
    |> transition([from: "refused", to: "active", via: "activate"], fn changes ->
      transit(changes)
    end)

    OwnerGrant
    |> transition([from: "superseded", to: "active", via: "activate"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.OwnerGrant.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
