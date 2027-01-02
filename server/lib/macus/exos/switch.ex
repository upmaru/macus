defmodule Macus.ExOS.Switch do
  @moduledoc """
  The owner's switch of all agents to exOS, and the rollback
  (`Macus.Store.RouteGate`).

  ## The switch

  It is refused while anything that it needs is missing, before a request is
  interrupted. `missing/1` names all of it. Some of it is not built yet, and is
  always missing. So every installed Macus refuses the switch, also one whose
  exOS runs. A task that builds one of these replaces its entry in `@not_built`
  with a check.

  ## The rollback

  It needs nothing, because it is for a stage that failed. It works without
  exOS. It gives no agent its earlier access back: a token from before it
  reaches no instance until the owner connects that agent again. What exOS
  still has of the agents' grants is withdrawn
  (`Macus.ExOS.OwnerGrantsDelivery`).

  Tests replace what is missing with `config :macus, Macus.ExOS.Switch,
  missing: {module, function, args}`. No release sets it.
  """

  alias Macus.{Configuration, Incus, Store}
  alias Macus.Access.{Grants, Projects}
  alias Macus.ExOS.{Baseline, Client, Identity, OwnerGrantsDelivery}
  alias Macus.Store.RouteGate

  # Codes of what does not exist yet, with the task that builds it.
  @not_built [
    # 2.5, with a release of exOS that has the operations
    :instance_reads,
    # 2.11
    :owner_approvals,
    # 3.1 of add-agent-repo-projects. Agents can ask for one as soon as they use exOS
    # (`Macus.MCP.ProjectRequest`). Macus can carry out an answer (`Macus.Access.Opening`),
    # but the owner has no command to give one yet.
    :project_requests,
    # 2.22
    :journal_checkpoint,
    # 2.2, 2.3
    :live_data,
    # 2.13. The `macus` that has the command for the switch has the new texts.
    :app_texts
  ]

  @type requirement ::
          :exos_connection
          | :exos_answers
          | :exos_policy
          | :agent_projects
          | :own_projects
          | :incus_connection
          | :incus_access
          | :exos_baseline
          | :reader_key
          | :signing_key
          | :other_host
          | :host_unknown
          | :instance_reads
          | :owner_approvals
          | :project_requests
          | :journal_checkpoint
          | :live_data
          | :app_texts

  @doc "What the switch still needs, in the order in which it is told."
  @spec missing(Configuration.t()) :: [requirement()]
  def missing(state) do
    case Application.get_env(:macus, __MODULE__, [])[:missing] do
      {module, function, args} ->
        apply(module, function, [state | args])

      nil ->
        # Both ask the VM, and the owner's command waits for them.
        baseline = Task.async(fn -> Baseline.Status.missing(state) end)
        found = connection() ++ projects(state) ++ Incus.Access.missing(state)
        found ++ Task.await(baseline, :infinity) ++ reader_key(state) ++ @not_built
    end
  end

  defp connection do
    case Macus.MCP.ExOS.client() do
      {:ok, %Client{}} ->
        case OwnerGrantsDelivery.view() do
          %{problem: :invalid_policy} -> [:exos_policy]
          %{answers: true} -> []
          _ -> [:exos_answers]
        end

      _ ->
        [:exos_connection]
    end
  end

  defp projects(state) do
    case Store.run(state, fn -> {Projects.list(), Grants.beyond?()} end) do
      {[_ | _], false} -> []
      {[_ | _], true} -> [:own_projects]
      _ -> [:agent_projects]
    end
  end

  # exOS has it only once it is the current one.
  defp reader_key(state) do
    with {:ok, _state, uid} <- Macus.Auth.owner(),
         %{reader_key: id, problem: nil} when id != nil <- Identity.status(state, uid) do
      []
    else
      # The key itself may be in order then.
      %{problem: problem} when problem in [:other_host, :host_unknown] -> [problem]
      %{problem: {:signing_key, _reason}} -> [:signing_key]
      _ -> [:reader_key]
    end
  end

  @doc "What is missing, for the owner."
  @spec describe(requirement()) :: String.t()
  def describe(:exos_connection), do: "This Macus is not connected to exOS."
  def describe(:exos_answers), do: "exOS does not answer."
  def describe(:exos_policy), do: "Macus cannot read the policy that exOS returned."
  def describe(:agent_projects), do: "You have not named the projects that agents may use."

  def describe(:own_projects),
    do: "An agent would get a project at exOS that you did not give to it."

  def describe(:incus_connection), do: "This Macus does not let exOS use Incus yet."

  def describe(:incus_access),
    do: "exOS cannot use Incus in every project for agents yet. macus doctor says why."

  def describe(:exos_baseline),
    do: "exOS does not use your present list of projects for agents yet. macus doctor says why."

  def describe(:reader_key),
    do: "Macus has no key to read what exOS records, and without one exOS runs nothing."

  def describe(:signing_key),
    do: "Macus cannot use the key with which it signs its requests to exOS."

  def describe(problem) when problem in [:other_host, :host_unknown],
    do: problem |> Identity.describe() |> elem(1)

  def describe(:instance_reads),
    do: "Macus cannot confirm yet that exOS lets agents look at instances."

  def describe(:owner_approvals),
    do: "Macus cannot show you yet what an agent asks for, so you could not approve it."

  def describe(:project_requests),
    do: "You cannot answer yet when an agent asks you for a project."

  def describe(:journal_checkpoint), do: "Macus has not verified exOS's journal yet."

  def describe(:live_data),
    do: "Live data and the names of containers do not come from exOS yet."

  def describe(:app_texts),
    do: "The Macus app would still describe what agents could do before the switch."

  @doc """
  The current route, how often it changed, the route that a change under way
  will bring, and what the switch still needs.
  """
  @spec status(Configuration.t()) ::
          {:ok,
           %{
             route: String.t(),
             count: non_neg_integer(),
             changing: String.t() | nil,
             era: reference(),
             missing: [requirement()]
           }}
          | {:error, :store_unavailable}
  def status(state) do
    with {:ok, status} <- RouteGate.status(state) do
      missing = if status.route == "exos", do: [], else: missing(state)
      {:ok, Map.put(status, :missing, missing)}
    end
  end

  @doc """
  Moves all agents to `route` as the owner of `uid`. `changed` is false when
  they use it already, so a command that lost its answer can be repeated.

  Without `confirmed` nothing is ever changed. The command cannot check that
  alone, because another one may change the route after it has looked.

  A change under way goes on when the command that began it is gone. So while a
  switch waits, agents are not on the direct route for good. A confirmed
  rollback then cancels it, which is `cancelled`. Any other change is refused
  with `:route_changing`. A confirmed rollback always reaches the gate, so that
  it also stops a switch that has not come that far.
  """
  @spec change(Configuration.t(), non_neg_integer(), term(), boolean()) ::
          {:ok,
           %{
             route: String.t(),
             changed: boolean(),
             cancelled: boolean(),
             ended: non_neg_integer()
           }}
          | {:error, {:switch_refused, [requirement()]} | term()}
  def change(state, uid, "direct", true), do: move(state, uid, "direct", nil)

  def change(state, uid, route, confirmed) when route in ["exos", "direct"] do
    with {:ok, status} <- status(state) do
      cond do
        status.changing != nil ->
          {:error, :route_changing}

        status.route == route ->
          {:ok, unchanged(route)}

        route == "exos" and status.missing != [] ->
          {:error, {:switch_refused, status.missing}}

        not confirmed ->
          {:error, :route_not_confirmed}

        true ->
          move(state, uid, route, status.era)
      end
    end
  end

  def change(_state, _uid, _route, _confirmed), do: {:error, :invalid_route}

  defp move(state, uid, route, era) do
    case RouteGate.change(state, uid, route, era) do
      {:ok, %{ended: ended}} -> {:ok, %{unchanged(route) | changed: true, ended: ended}}
      {:cancelled, ended} -> {:ok, %{unchanged(route) | cancelled: true, ended: ended}}
      # Another command was faster.
      {:error, :unchanged} -> {:ok, unchanged(route)}
      # The last ones were removed meanwhile.
      {:error, :no_agent_projects} -> {:error, {:switch_refused, [:agent_projects]}}
      {:error, :own_projects} -> {:error, {:switch_refused, [:own_projects]}}
      error -> error
    end
  end

  defp unchanged(route), do: %{route: route, changed: false, cancelled: false, ended: 0}
end
