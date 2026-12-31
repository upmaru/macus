defmodule Macus.Store.AgentImageVersion do
  @moduledoc """
  One exact version of an image that the owner allowed for agents
  (`Macus.Store.AgentImage`): its full fingerprint, the date of the version on the
  image server, and whether Macus copied it into Incus. Macus deletes only
  versions that it copied.

  | State | Meaning |
  | --- | --- |
  | `copying` | Incus adds it to the agent projects. No policy names it |
  | `current` | The version that the image's name means |
  | `previous` | An earlier one that exOS may still need |
  | `dropped` | exOS has confirmed owner grants without it |
  | `failed` | Incus could not add it to every agent project |

  The baseline lists the versions that are `current` or `previous`, also those of
  a removed image (`Macus.Store.ExOSBaselines`).

  Graph (`Transitions`): `copying` → `current` (take) or `failed` (fail),
  `current` → `previous` (replace), and `previous` → `dropped` (drop). Each image
  has at most one `current` version.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "agent_image_versions" do
    belongs_to :agent_image, Macus.Store.AgentImage
    field :fingerprint, :string
    field :released_at, :utc_datetime_usec
    field :copied, :boolean, default: false
    field :current_state, :string, default: "copying"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of a version of an image."
    alias Macus.Store.{Actor, AgentImageVersion}

    use Eventful, parent: {:agent_image_version, AgentImageVersion}, actor: {:actor, Actor}

    handle(:transitions, using: AgentImageVersion.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The graph of a version of an image."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.AgentImageVersion

    AgentImageVersion
    |> transition([from: "copying", to: "current", via: "take"], fn changes ->
      transit(changes)
    end)

    AgentImageVersion
    |> transition([from: "copying", to: "failed", via: "fail"], fn changes ->
      transit(changes)
    end)

    AgentImageVersion
    |> transition([from: "current", to: "previous", via: "replace"], fn changes ->
      transit(changes)
    end)

    AgentImageVersion
    |> transition([from: "previous", to: "dropped", via: "drop"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.AgentImageVersion.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
