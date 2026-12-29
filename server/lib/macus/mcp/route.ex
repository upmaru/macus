defmodule Macus.MCP.Route do
  @moduledoc """
  Which path a `/mcp` request takes for workload operations: Macus's own
  executors (`:direct`) or exOS (`:exos`).

  `of/1` is the path for one call and its token. It is `:ended` on the direct
  route for a token from before a rollback, which reaches no workload until the
  owner connects the agent again.

  It is read from the store for every request. Only the owner changes it
  (`Macus.ExOS.Switch`). That is refused until everything it needs is built, so
  it is `:direct` on every installed Macus.

  `admit/1` runs a call for which the route must stay the same until it ends.

  `:unknown` means that the store did not say. No Incus operation runs then,
  since after a switch the direct path would go around exOS.
  """

  alias Macus.Store
  alias Macus.Store.{RouteGate, WorkloadRoutes}

  @type t :: :direct | :exos | :unknown

  @doc "The path of a call by the verified caller in `context`, from the store."
  @spec of(TamaMCP.Context.t()) :: t() | :ended
  def of(%TamaMCP.Context{claims: claims}) do
    # The token's ID comes from its verifier, never from the request.
    token_id = with %{"token_id" => id} when is_binary(id) <- claims, do: id, else: (_ -> nil)
    now = DateTime.utc_now()
    ask(fn -> WorkloadRoutes.path(token_id, now) end)
  end

  @doc """
  Runs `fun` as a request that takes the route (`Macus.Store.RouteGate`). The
  route is read within it. While the owner changes the route nothing runs, and
  the answer says so.
  """
  @spec admit((-> map())) :: map()
  def admit(fun) do
    case Macus.Auth.owner() do
      {:ok, state, _uid} ->
        case RouteGate.run(state, fun) do
          {:ok, answer} -> answer
          :closed -> Macus.MCP.route_changing()
          :unavailable -> Macus.MCP.unavailable()
        end

      :error ->
        fun.()
    end
  end

  @doc "The current route. Without a configured state there is only the direct one."
  @spec current() :: t()
  def current, do: ask(&WorkloadRoutes.current/0)

  defp ask(question) do
    case Macus.Auth.owner() do
      {:ok, state, _uid} ->
        case Store.run(state, question) do
          "direct" -> :direct
          "exos" -> :exos
          "none" -> :ended
          _ -> :unknown
        end

      :error ->
        :direct
    end
  rescue
    _ -> :unknown
  catch
    :exit, _ -> :unknown
  end
end
