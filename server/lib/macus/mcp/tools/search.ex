defmodule Macus.MCP.Tools.Search do
  @moduledoc """
  The `search` tool: finds the operations the caller's verified scopes
  allow, ranked across every cassette, through `TamaDEX.MCP.handle_search/3`
  (see `Macus.MCP.search/2`). Results only describe operations; running one
  still goes through `execute` and all its checks.

  It serves the direct route only (`Macus.MCP.Route`). If the route changed
  since the request arrived, nothing is searched. A token from before a rollback
  still finds the operations of its scopes, and `execute` tells what to do.
  """

  use Macus.MCP.DexTool, tool: :search_tool

  @impl TamaMCP.Tool
  def call(arguments, context) do
    Macus.MCP.Route.admit(fn ->
      case Macus.MCP.Route.current() do
        :direct -> Macus.MCP.search(arguments, context)
        # The route changed after this tool was chosen. Its own is chosen next time.
        :exos -> Macus.MCP.route_changing()
        :unknown -> Macus.MCP.unavailable()
      end
    end)
    |> Macus.MCP.DexTool.respond()
  end
end
