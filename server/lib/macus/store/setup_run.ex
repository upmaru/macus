defmodule Macus.Store.SetupRun do
  @moduledoc """
  A setup run imported from `STATE/setup/progress.jsonl`
  (`Macus.Store.SetupRuns`), as `ready`, `failed` or `interrupted`.

  Its graph (`Transitions`) is empty: a run has no transitions after its
  import, only its creation event. It is still governed with the
  `lock_version` lock, so any attempted transition is refused.
  """

  use Ecto.Schema
  use Eventful.Transitable

  import Ecto.Changeset

  alias __MODULE__.{Event, Transitions}

  Transitions
  |> governs(:current_state, on: Event, lock: :lock_version)

  @states ~w(ready failed interrupted)

  schema "setup_runs" do
    field :run_id, :string
    field :started_at, :utc_datetime
    field :finished_at, :utc_datetime
    field :last_step, :string
    field :current_state, :string
    field :lock_version, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "The states an imported run can have."
  def states, do: @states

  @doc "A new run's changeset."
  def changeset(run \\ %__MODULE__{}, attrs) do
    run
    |> cast(attrs, [:run_id, :started_at, :finished_at, :last_step, :current_state])
    |> validate_required([:run_id, :current_state])
    |> validate_length(:run_id, max: 128)
    |> validate_length(:last_step, max: 128)
    |> validate_inclusion(:current_state, @states)
    |> unique_constraint(:run_id)
  end

  defmodule Event do
    @moduledoc "Append-only events of a setup run."
    alias Macus.Store.{Actor, SetupRun}

    use Eventful, parent: {:setup_run, SetupRun}, actor: {:actor, Actor}

    handle(:transitions, using: SetupRun.Transitions)
  end

  defmodule Transitions do
    @moduledoc "The setup run graph: no transitions."
    use Eventful.Transition, repo: Macus.Repo

    @behaviour Eventful.Handler

    # Without a transition, eventful's handler finds no clause and refuses.
    def call(_actor, _run, _params), do: raise(FunctionClauseError)
  end

  defimpl Eventful.Transit do
    def perform(run, actor, event_name, opts \\ []),
      do: Macus.Store.Governed.perform(Macus.Store.SetupRun.Event, run, actor, event_name, opts)
  end
end
