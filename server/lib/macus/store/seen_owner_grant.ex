defmodule Macus.Store.SeenOwnerGrant do
  @moduledoc """
  What the owner grants document in exOS names, by its revision and digest
  (`Macus.Store.SeenOwnerGrants`). It can be one that Macus did not send.
  Without a document the revision is 0 and there is no digest.

  `names` is what `Macus.ExOS.OwnerGrants.names/3` found in it.

  | State | Meaning |
  | --- | --- |
  | `present` | The last one that Macus saw in exOS |
  | `replaced` | Macus has seen another one since |

  Graph (`Transitions`): `present` → `replaced` (replace). At most one is
  `present`. The same document that comes back is a new record.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "seen_owner_grants" do
    field :revision, :integer
    field :digest, :string
    field :names, :map
    field :current_state, :string, default: "present"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of an owner grants document in exOS."
    alias Macus.Store.{Actor, SeenOwnerGrant}

    use Eventful, parent: {:seen_owner_grant, SeenOwnerGrant}, actor: {:actor, Actor}

    handle(:transitions, using: SeenOwnerGrant.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The graph of an owner grants document in exOS."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.SeenOwnerGrant

    SeenOwnerGrant
    |> transition([from: "present", to: "replaced", via: "replace"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.SeenOwnerGrant.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
