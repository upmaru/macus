defmodule Macus.Store.ExOSBaseline do
  @moduledoc """
  One baseline of exOS's policy that Macus made (`Macus.ExOS.Baseline`), by its
  revision and digest. It is stored before it is sent. The record does not keep
  the document, but the `projects` in it and the `limits` for one container. So
  `Macus.Store.ExOSBaselines` still knows them after the owner closed a project or
  made the VM smaller. `size` is what the present VM gives one container.

  | State | Meaning |
  | --- | --- |
  | `sent` | Made to be sent. The VM may have it, but has not said so |
  | `stored` | The file in the VM has these bytes |
  | `active` | exOS uses it |
  | `refused` | exOS did not take it |
  | `superseded` | There is a later one |

  Graph (`Transitions`): `sent` → `stored` (store), `stored` → `active`
  (activate), `sent` and `stored` → `refused` (refuse), and `sent`, `stored` and
  `active` → `superseded` (supersede). All but `superseded` stay as they are when
  the VM has another size (resize). At most one is `sent`, `stored` or `active`.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "exos_baselines" do
    field :revision, :integer
    field :digest, :string
    field :projects, {:array, :string}, default: []
    field :limits, :map, default: %{}
    field :size, :map, default: %{}
    field :current_state, :string, default: "sent"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of a baseline."
    alias Macus.Store.{Actor, ExOSBaseline}

    use Eventful, parent: {:exos_baseline, ExOSBaseline}, actor: {:actor, Actor}

    handle(:transitions, using: ExOSBaseline.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The baseline graph."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.ExOSBaseline

    ExOSBaseline
    |> transition([from: "sent", to: "stored", via: "store"], fn changes ->
      transit(changes)
    end)

    ExOSBaseline
    |> transition([from: "stored", to: "active", via: "activate"], fn changes ->
      transit(changes)
    end)

    ExOSBaseline
    |> transition([from: "sent", to: "refused", via: "refuse"], fn changes ->
      transit(changes)
    end)

    ExOSBaseline
    |> transition([from: "stored", to: "refused", via: "refuse"], fn changes ->
      transit(changes)
    end)

    ExOSBaseline
    |> transition([from: "sent", to: "sent", via: "resize"], fn changes ->
      transit(changes)
    end)

    ExOSBaseline
    |> transition([from: "stored", to: "stored", via: "resize"], fn changes ->
      transit(changes)
    end)

    ExOSBaseline
    |> transition([from: "active", to: "active", via: "resize"], fn changes ->
      transit(changes)
    end)

    ExOSBaseline
    |> transition([from: "refused", to: "refused", via: "resize"], fn changes ->
      transit(changes)
    end)

    ExOSBaseline
    |> transition([from: "sent", to: "superseded", via: "supersede"], fn changes ->
      transit(changes)
    end)

    ExOSBaseline
    |> transition([from: "stored", to: "superseded", via: "supersede"], fn changes ->
      transit(changes)
    end)

    ExOSBaseline
    |> transition([from: "active", to: "superseded", via: "supersede"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.ExOSBaseline.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
