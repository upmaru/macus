defmodule Macus.Store.WorkloadRoute do
  @moduledoc """
  The route agent requests take, one record keyed `"agents"`: `direct` for
  Macus's own executors or `exos` for exOS (`Macus.Store.WorkloadRoutes`).
  There is no record before the first change; the route is then `direct`.

  Graph (`Transitions`): `direct` → `exos` (switch), `exos` → `direct`
  (roll_back). Every transition raises `lock_version` by one and nothing
  else does, so it is the number of route changes. The database refuses an
  update that breaks this rule, and every deletion.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  schema "workload_routes" do
    field :key, :string, default: "agents"
    field :current_state, :string, default: "direct"
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  defmodule Event do
    @moduledoc "Append-only events of the workload route."
    alias Macus.Store.{Actor, WorkloadRoute}

    use Eventful, parent: {:workload_route, WorkloadRoute}, actor: {:actor, Actor}

    handle(:transitions, using: WorkloadRoute.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The workload route graph."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    alias Macus.Store.WorkloadRoute

    WorkloadRoute
    |> transition([from: "direct", to: "exos", via: "switch"], fn changes ->
      transit(changes)
    end)

    WorkloadRoute
    |> transition([from: "exos", to: "direct", via: "roll_back"], fn changes ->
      transit(changes)
    end)
  end

  defimpl Eventful.Transit do
    def perform(route, actor, event_name, opts \\ []),
      do:
        Macus.Store.Governed.perform(
          Macus.Store.WorkloadRoute.Event,
          route,
          actor,
          event_name,
          opts
        )
  end
end
