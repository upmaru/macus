defmodule Macus.Store.ExOSCertificate do
  @moduledoc """
  A certificate with which exOS uses Incus, as the VM named it
  (`Macus.Store.ExOSAccess`). The VM makes it and keeps its private key. Macus
  knows only the public facts here: `fingerprint`, the SHA-256 in lowercase
  hex, `generation` and `not_after`, its end. They never change.

  | State | Meaning |
  | --- | --- |
  | `current` | The VM uses it |
  | `replacing` | The owner wants another one, and the VM has not named it yet |
  | `replaced` | The owner wanted another one, and the VM then named another one. This is final |
  | `gone` | The VM named another one that nobody asked for |

  Graph (`Transitions`): `current` → `replacing` (replace) → `replaced`
  (confirm), `current` → `gone` (lose), and `gone` → `current` (return), when a
  restored backup brings it back. A backup of a replaced certificate leaves
  it `replaced` (restore) and requires a new confirmation of removal.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "exos_certificates" do
    field :fingerprint, :string
    field :generation, :integer
    field :not_after, :utc_datetime_usec
    field :current_state, :string, default: "current"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of a certificate of exOS."
    alias Macus.Store.{Actor, ExOSCertificate}

    use Eventful, parent: {:exos_certificate, ExOSCertificate}, actor: {:actor, Actor}

    handle(:transitions, using: ExOSCertificate.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The graph of a certificate of exOS."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.ExOSCertificate

    ExOSCertificate
    |> transition([from: "current", to: "replacing", via: "replace"], fn changes ->
      transit(changes)
    end)

    ExOSCertificate
    |> transition([from: "replacing", to: "replaced", via: "confirm"], fn changes ->
      transit(changes)
    end)

    ExOSCertificate
    |> transition([from: "replaced", to: "replaced", via: "restore"], fn changes ->
      transit(changes)
    end)

    ExOSCertificate
    |> transition([from: "current", to: "gone", via: "lose"], fn changes ->
      transit(changes)
    end)

    ExOSCertificate
    |> transition([from: "gone", to: "current", via: "return"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.ExOSCertificate.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
