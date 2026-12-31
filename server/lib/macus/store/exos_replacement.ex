defmodule Macus.Store.ExOSReplacement do
  @moduledoc """
  The owner's request for another certificate of exOS that the present
  certificate cannot have as `replacing` (`Macus.Store.ExOSAccess`). There are
  two such cases. The VM has named no certificate, because the store is new and
  the files in the VM are damaged. Or the present one is `replacing` already, and
  the files of the next one were damaged before the VM named it.

  `generation` is the one that the last list for this request asked for.

  | State | Meaning |
  | --- | --- |
  | `asked` | The owner asked, and no list says so yet |
  | `sent` | A list asks for `generation`. The VM has not named a certificate |
  | `done` | The VM named a certificate. This is final |

  Graph (`Transitions`): `asked` → `sent` (send), `sent` → `asked` (ask), when
  the owner asks once more, and `asked`, `sent` → `done` (confirm).
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "exos_replacements" do
    field :generation, :integer
    field :current_state, :string, default: "asked"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of a request for another certificate."
    alias Macus.Store.{Actor, ExOSReplacement}

    use Eventful, parent: {:exos_replacement, ExOSReplacement}, actor: {:actor, Actor}

    handle(:transitions, using: ExOSReplacement.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The graph of a request for another certificate."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.ExOSReplacement

    ExOSReplacement
    |> transition([from: "asked", to: "sent", via: "send"], fn changes ->
      transit(changes)
    end)

    ExOSReplacement
    |> transition([from: "sent", to: "asked", via: "ask"], fn changes ->
      transit(changes)
    end)

    ExOSReplacement
    |> transition([from: "asked", to: "done", via: "confirm"], fn changes ->
      transit(changes)
    end)

    ExOSReplacement
    |> transition([from: "sent", to: "done", via: "confirm"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.ExOSReplacement.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
