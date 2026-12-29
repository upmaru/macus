defmodule Macus.MCP.Tools.Search do
  @moduledoc """
  The `search` tool: finds the operations the caller's verified scopes
  allow, ranked across every cassette, through `TamaDEX.MCP.handle_search/3`
  (see `Macus.MCP.search/2`). Results only describe operations; running one
  still goes through `execute` and all its checks.

  The server chooses it while agents use the direct route (`Macus.MCP.Route`).
  What it searches is decided once the request is admitted, by the route that
  holds then. A token from before a rollback
  still finds the operations of its scopes, and `execute` tells what to do.
  """

  use Macus.MCP.DexTool, tool: :search_tool

  @impl TamaMCP.Tool
  def call(arguments, context) do
    case search(arguments, context) do
      # The route changed after this tool was chosen, and exOS did not answer.
      # This tool's answer has no field to say so.
      %{"unavailable" => _} -> Macus.MCP.route_changing()
      answer -> answer
    end
    |> Macus.MCP.DexTool.respond()
  end

  @doc """
  Searches on the route that agents have once the request is admitted. The tool,
  whose definition the server chose earlier, does not decide it.
  """
  @spec search(map(), TamaMCP.Context.t()) :: map()
  def search(arguments, context) do
    Macus.MCP.Route.admit(fn ->
      case Macus.MCP.Route.current() do
        :direct -> Macus.MCP.search(arguments, context)
        :exos -> Macus.MCP.ExOS.search(arguments, context)
        :unknown -> Macus.MCP.unavailable()
      end
    end)
  end
end
