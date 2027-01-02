defmodule Macus.Access.Image do
  @moduledoc """
  An image that the owner allowed for agents, by its name on the image server,
  such as `debian/13`. Its exact versions are `Macus.Access.ImageVersion`.

  Graph (`Transitions`): `active` → `removed` (remove). A name that the owner
  gives again is a new record. The versions of a removed image have states of
  their own, so exOS can still have them for a while.

  The owner adds and removes them with `macus mcp client images`
  (`Macus.Incus.Images`).
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "agent_images" do
    field :name, :string
    field :current_state, :string, default: "active"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Records the transitions of an image for agents in `Macus.Store.Event`."
    use Eventful, recorder: Macus.Store.Event

    handle(:transitions, using: Transitions)
  end

  defmodule Transitions do
    @moduledoc "The graph of an image for agents."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Access.Image

    Image
    |> transition([from: "active", to: "removed", via: "remove"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(record, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Access.Image.Event,
          record,
          actor,
          event_name,
          opts
        )
  end
end
