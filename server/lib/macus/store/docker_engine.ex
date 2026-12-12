defmodule Macus.Store.DockerEngine do
  @moduledoc """
  The Docker engine's state, one record keyed `"engine"` (formerly
  `server/docker.json`, read through `Macus.Docker.State`): whether Docker
  is enabled, the Incus project and instance, the catalog entry and image
  fingerprint last ensured, Compose placements and preferences, and the
  governed engine state.

  Graph (`Transitions`): `absent` → `creating` (create), `creating` →
  `ready` (finish), `creating` → `failed` (fail), `ready` → `stopped`
  (stop), `stopped` → `ready` (start), `failed` → `creating` (retry).
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "docker_engines" do
    field :key, :string, default: "engine"
    field :enabled, :boolean, default: false
    field :project, :string
    field :instance, :string
    field :catalog_id, :string
    field :fingerprint, :string
    field :compose_default_native, :boolean
    field :compose_placements, :map
    field :forward_ports, :boolean
    field :current_state, :string, default: "absent"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @fields [
    :enabled,
    :project,
    :instance,
    :catalog_id,
    :fingerprint,
    :compose_default_native,
    :compose_placements,
    :forward_ports
  ]

  @doc "Changes the engine's ungoverned fields."
  def changeset(engine \\ %__MODULE__{}, attrs) do
    engine
    |> cast(attrs, @fields)
    |> validate_required([:enabled])
    |> unique_constraint(:key)
  end

  defmodule Event do
    @moduledoc "Append-only events of the Docker engine."
    alias Macus.Store.{Actor, DockerEngine}

    use Eventful, parent: {:docker_engine, DockerEngine}, actor: {:actor, Actor}

    handle(:transitions, using: DockerEngine.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The Docker engine graph."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.DockerEngine

    DockerEngine
    |> transition([from: "absent", to: "creating", via: "create"], fn changes ->
      transit(changes)
    end)

    DockerEngine
    |> transition([from: "creating", to: "ready", via: "finish"], fn changes ->
      transit(changes)
    end)

    DockerEngine
    |> transition([from: "creating", to: "failed", via: "fail"], fn changes ->
      transit(changes)
    end)

    DockerEngine
    |> transition([from: "ready", to: "stopped", via: "stop"], fn changes ->
      transit(changes)
    end)

    DockerEngine
    |> transition([from: "stopped", to: "ready", via: "start"], fn changes ->
      transit(changes)
    end)

    DockerEngine
    |> transition([from: "failed", to: "creating", via: "retry"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(engine, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.DockerEngine.Event,
          engine,
          actor,
          event_name,
          opts
        )
  end
end
