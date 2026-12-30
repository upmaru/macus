defmodule Macus.Store.ExOSHost do
  @moduledoc """
  The host ID of this installation, one record keyed `"host"`
  (`Macus.Store.ExOSIdentity`). It is `macus-` and 32 random hex characters, and
  says nothing about the Mac or its owner. The database refuses another
  `host_id`, a second record and a deletion.

  The first event says where the ID is from: `make`, or `adopt` for one that the
  data disk already had.

  Graph (`Transitions`): `chosen` → `installed` (install) once the appliance
  names this host, and `installed` → `chosen` (new_disk) when it has a data disk
  without a host. The ID stays the same.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "exos_hosts" do
    field :key, :string, default: "host"
    field :host_id, :string
    field :current_state, :string, default: "chosen"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of the host ID."
    alias Macus.Store.{Actor, ExOSHost}

    use Eventful, parent: {:exos_host, ExOSHost}, actor: {:actor, Actor}

    handle(:transitions, using: ExOSHost.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The host ID graph."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.ExOSHost

    ExOSHost
    |> transition([from: "chosen", to: "installed", via: "install"], fn changes ->
      transit(changes)
    end)

    ExOSHost
    |> transition([from: "installed", to: "chosen", via: "new_disk"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(host, actor, event_name, opts \\ []),
      do: Macus.Store.Governed.perform(Macus.Store.ExOSHost.Event, host, actor, event_name, opts)
  end
end
