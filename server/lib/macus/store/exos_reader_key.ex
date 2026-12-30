defmodule Macus.Store.ExOSReaderKey do
  @moduledoc """
  One reader key of this installation, by its ID (`Macus.Store.ExOSIdentity`).
  The key itself is only in its file (`Macus.ExOS.ReaderKey`), which is on disk
  before there is a record. The first event says where the record is from:
  `make`, `replace`, or `report` for a key that only the appliance knew, for
  which there may be no file.

  Graph (`Transitions`): `new` → `current` (activate) once the appliance reports
  it, `current` → `retired` (retire) when another one takes its place, and `new`
  → `retired` (discard) if its file was lost before exOS had it. At most one is
  `new` and one `current`. A retired key still opens what was sealed to it, so
  no record is ever deleted.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "exos_reader_keys" do
    field :key_id, :string
    field :current_state, :string, default: "new"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of a reader key."
    alias Macus.Store.{Actor, ExOSReaderKey}

    use Eventful, parent: {:exos_reader_key, ExOSReaderKey}, actor: {:actor, Actor}

    handle(:transitions, using: ExOSReaderKey.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The reader key graph."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.ExOSReaderKey

    ExOSReaderKey
    |> transition([from: "new", to: "current", via: "activate"], fn changes ->
      transit(changes)
    end)

    ExOSReaderKey
    |> transition([from: "current", to: "retired", via: "retire"], fn changes ->
      transit(changes)
    end)

    ExOSReaderKey
    |> transition([from: "new", to: "retired", via: "discard"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(key, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.ExOSReaderKey.Event,
          key,
          actor,
          event_name,
          opts
        )
  end
end
