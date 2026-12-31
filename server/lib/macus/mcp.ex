defmodule Macus.MCP do
  @moduledoc """
  Boundary for the Macus `/mcp` endpoint. It advertises exactly two
  maintained TamaMCP tools, `search` and `execute`, over one catalogue of
  `Opsmaru.Incus.Operations.Composite` descriptors and Macus-owned runtime
  operations. The tama-dex index (`Macus.Dex`) backs both tools; `execute`
  runs shared operations through `Opsmaru.Incus.Operations.Composite.run/3`
  with verified caller scopes and the Macus operations host. Operations are
  synchronous; durable MCP tasks are deferred.

  Native operations (source `opsmaru_incus_native`) run through
  `Macus.Dex.NativeExecutor` and need `incus.native.*` scopes. A token
  carries those only when its owner issued it with them explicitly; the
  composite `incus.*` scopes never imply them, so a caller without them can
  neither find nor run a native operation.

  This is the direct route, which every installed Macus uses. The tools choose
  the route for each call (`Macus.MCP.Route`); `Macus.MCP.ExOS` is the other.
  """

  alias Macus.MCP.{CallLimit, ProjectRequest}

  @doc """
  Executors by operation source: `opsmaru_incus` runs through
  `Macus.Dex.IncusExecutor`, `opsmaru_incus_native` through
  `Macus.Dex.NativeExecutor` and `macus` through `Macus.Dex.RuntimeExecutor`.
  """
  @spec executors() :: %{String.t() => module() | {module(), keyword()}}
  def executors,
    do: %{
      "opsmaru_incus" => Macus.Dex.IncusExecutor,
      "opsmaru_incus_native" => Macus.Dex.NativeExecutor,
      "macus" => Macus.Dex.RuntimeExecutor
    }

  @doc "The caller as tama-dex and the executors see it: its verified scopes, or none."
  @spec caller(TamaMCP.Context.t()) :: TamaMCP.Context.t()
  def caller(%TamaMCP.Context{scopes: scopes} = context) when is_list(scopes), do: context
  def caller(%TamaMCP.Context{} = context), do: %{context | scopes: []}

  @doc """
  Handles a `search` call for a verified TamaMCP context. Returns the
  tama-dex response map; `not_ready` when the operation index is not
  running or doesn't answer within `Macus.MCP.CallLimit.call_ms/0`.
  """
  @spec search(map(), TamaMCP.Context.t(), GenServer.server()) :: map()
  def search(arguments, %TamaMCP.Context{} = context, index \\ Macus.Dex.index()) do
    result =
      CallLimit.run(CallLimit.call_ms(), fn ->
        available(fn -> TamaDEX.MCP.handle_search(index, arguments, caller(context)) end)
      end)

    case result do
      {:ok, response} -> response
      :timeout -> unavailable()
      :ended -> route_changing()
    end
  end

  @doc """
  Handles an `execute` call for a verified TamaMCP context. Returns the
  tama-dex response map; `not_ready` with `"dispatched" => false` when the
  operation index is not running.

  The call may take `Macus.MCP.CallLimit.execute/1`. One that reaches its
  limit is ended and answered with `dispatch_failed` and `"dispatched" =>
  true`, since the operation may have taken effect. It is never sent again.
  The same holds for one that ends because the owner changes the route.
  `executors` are the only ones that can run it.
  """
  @spec execute(map(), TamaMCP.Context.t(), GenServer.server(), map()) :: map()
  def execute(
        arguments,
        %TamaMCP.Context{} = context,
        index \\ Macus.Dex.index(),
        executors \\ executors()
      ) do
    limit = CallLimit.execute(arguments)

    result =
      CallLimit.run(limit, fn ->
        available(fn ->
          TamaDEX.MCP.handle_execute(index, arguments, caller(context), executors)
        end)
      end)

    case result do
      {:ok, response} -> response
      :timeout -> timed_out(limit)
      :ended -> ended()
    end
  end

  @host "macus"

  @doc """
  `execute/2` for a token from before a rollback. Only Macus's own executor can
  run, whatever the arguments or the index say. A call or a batch that names
  any other operation is refused whole.
  """
  @spec execute_ended(map(), TamaMCP.Context.t(), GenServer.server()) :: map()
  def execute_ended(arguments, context, index \\ Macus.Dex.index()) do
    if workload?(arguments),
      do: connect_again(context.principal),
      else: execute(arguments, context, index, Map.take(executors(), [@host]))
  end

  @doc """
  Whether a call names nothing but Macus's own operations. It needs no route
  then, and runs in the same way on each. `macus_project_request` exists on one
  route alone, so it takes the route.
  """
  @spec host_only?(map()) :: boolean()
  def host_only?(%{"steps" => [_ | _] = steps} = arguments),
    do: not is_map_key(arguments, "cassette") and Enum.all?(steps, &host_only?/1)

  def host_only?(%{"cassette" => @host} = arguments),
    do: not is_map_key(arguments, "steps") and not ProjectRequest.named?(arguments)

  def host_only?(_arguments), do: false

  defp workload?(%{"steps" => steps}) when is_list(steps), do: Enum.any?(steps, &workload?/1)
  defp workload?(%{"cassette" => cassette}), do: cassette != @host
  defp workload?(_arguments), do: false

  defp connect_again(principal) do
    how =
      case principal do
        "agent:" <> name -> "connect this agent again: macus mcp client add #{name}"
        _ -> "issue a new token: macus server token issue"
      end

    %{
      "error" => %{
        "kind" => "not_found",
        "dispatched" => false,
        "message" => "This token's access to instances has ended. The owner has to #{how}",
        "details" => %{"code" => "access_ended"}
      }
    }
  end

  defp available(fun) do
    fun.()
  catch
    :exit, _reason -> unavailable()
  end

  defp timed_out(limit) do
    %{
      "error" => %{
        "kind" => "dispatch_failed",
        "dispatched" => true,
        "message" =>
          "No result within #{div(limit, 1_000)} seconds. The operation may have taken effect. " <>
            "Check its state before trying again."
      }
    }
  end

  defp ended do
    %{
      "error" => %{
        "kind" => "dispatch_failed",
        "dispatched" => true,
        "message" =>
          "The owner is changing how agents reach instances, so Macus ended this call. " <>
            "The operation may have taken effect. Check its state before trying again.",
        "details" => %{"code" => "route_changing"}
      }
    }
  end

  @doc "The answer while the owner changes the route. Nothing was asked or run."
  @spec route_changing() :: map()
  def route_changing do
    %{
      "error" => %{
        "kind" => "not_ready",
        "dispatched" => false,
        "message" =>
          "The owner is changing how agents reach instances. Nothing was run. Try again shortly.",
        "details" => %{"code" => "route_changing"}
      }
    }
  end

  @doc "The answer when nothing was asked or run. The caller may try again."
  @spec unavailable() :: map()
  def unavailable do
    %{
      "error" => %{
        "kind" => "not_ready",
        "dispatched" => false,
        "message" => "The operation index is not available. Try again shortly."
      }
    }
  end
end
