defmodule Macus.MCP.Tools.ExOSSearch do
  @moduledoc """
  The `search` tool while agents reach Incus through exOS
  (`Macus.MCP.ExOS.search/2`). It differs from `Macus.MCP.Tools.Search` in its
  description, which states what exOS takes and how to ask again, and in one
  optional field of its answer, which names exOS when it was not searched.
  """

  use Macus.MCP.DexTool, tool: :exos_search_tool

  @impl TamaMCP.Tool
  def call(arguments, context) do
    Macus.MCP.Route.admit(fn ->
      case Macus.MCP.Route.current() do
        :exos -> Macus.MCP.ExOS.search(arguments, context)
        # The route changed after this tool was chosen. Its own is chosen next time.
        :direct -> Macus.MCP.route_changing()
        :unknown -> Macus.MCP.unavailable()
      end
    end)
    |> Macus.MCP.DexTool.respond()
  end
end
