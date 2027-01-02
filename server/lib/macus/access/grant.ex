defmodule Macus.Access.Grant do
  @moduledoc """
  What one agent may do at exOS, as Macus wrote it there or is about to
  (`Macus.Access.Grants`).

  `principal` is the agent's, `agent:NAME`. `access` is `look` for the reads
  or `changes` for what the owner agreed that the agent may ask for.
  `operations` and `projects` are exactly those, so an operation that comes
  later is not part of an earlier agreement. The projects get fewer once exOS
  has confirmed that it has one no more that the agent lost. `asked` are the
  projects that an active grant gets in addition, until exOS has them. An
  agreement to changes can be `active` without a project. Then there is nothing
  that exOS could have. `images` are the
  names of the images that the owner agreed to for changes. `route_count` is the
  number of route changes at the time of the agreement.

  | State | Meaning |
  | --- | --- |
  | `requested` | Not confirmed by exOS yet |
  | `active` | exOS has it in force |
  | `refused` | exOS did not take it, or was never asked |
  | `unanswered` | An agreement whose answer was lost, so the owner was told that it failed. It is to be taken back |
  | `withdrawing` | The agent lost this access. exOS has not confirmed that it is gone |
  | `withdrawn` | exOS does not have it any more |

  Graph (`Transitions`): `requested` → `active` (activate), `refused`
  (refuse), `unanswered` (lose) or `withdrawing` (withdraw), `active` and
  `unanswered` → `withdrawing` (withdraw), `unanswered` and `withdrawing` →
  `withdrawn` (confirm). `requested` and `active` stay as they are when lost
  projects are taken out of the record (narrow), and when the agent has another
  project that the owner gave to it (widen). `active` stays when exOS has that one
  too (activate), and when exOS has the grant in other projects than the record
  says, as after a restored data disk (see). An agreement that is still `requested`
  is not widened: it is what the owner has just been asked.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "agent_grants" do
    field :principal, :string
    field :access, :string
    field :operations, {:array, :string}
    field :projects, {:array, :string}
    field :asked, {:array, :string}, default: []
    field :images, {:array, :string}, default: []
    field :route_count, :integer
    field :current_state, :string, default: "requested"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Records the transitions of an agent grant in `Macus.Store.Event`."
    use Eventful, recorder: Macus.Store.Event

    handle(:transitions, using: Transitions)
  end

  defmodule Transitions do
    @moduledoc "The agent grant graph."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Access.Grant

    Grant
    |> transition([from: "requested", to: "active", via: "activate"], fn changes ->
      transit(changes)
    end)

    Grant
    |> transition([from: "active", to: "active", via: "activate"], fn changes ->
      transit(changes)
    end)

    Grant
    |> transition([from: "requested", to: "requested", via: "narrow"], fn changes ->
      transit(changes)
    end)

    Grant
    |> transition([from: "requested", to: "requested", via: "widen"], fn changes ->
      transit(changes)
    end)

    Grant
    |> transition([from: "active", to: "active", via: "narrow"], fn changes ->
      transit(changes)
    end)

    Grant
    |> transition([from: "active", to: "active", via: "widen"], fn changes ->
      transit(changes)
    end)

    Grant
    |> transition([from: "active", to: "active", via: "see"], fn changes ->
      transit(changes)
    end)

    Grant
    |> transition([from: "requested", to: "refused", via: "refuse"], fn changes ->
      transit(changes)
    end)

    Grant
    |> transition([from: "requested", to: "unanswered", via: "lose"], fn changes ->
      transit(changes)
    end)

    Grant
    |> transition([from: "requested", to: "withdrawing", via: "withdraw"], fn changes ->
      transit(changes)
    end)

    Grant
    |> transition([from: "active", to: "withdrawing", via: "withdraw"], fn changes ->
      transit(changes)
    end)

    Grant
    |> transition([from: "unanswered", to: "withdrawing", via: "withdraw"], fn changes ->
      transit(changes)
    end)

    Grant
    |> transition([from: "unanswered", to: "withdrawn", via: "confirm"], fn changes ->
      transit(changes)
    end)

    Grant
    |> transition([from: "withdrawing", to: "withdrawn", via: "confirm"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Access.Grant.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
