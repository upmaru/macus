defmodule Macus.MCP.Tools.Execute do
  @moduledoc """
  The `execute` tool: runs one operation, addressed by cassette and
  operation ID, through `TamaDEX.MCP.handle_execute/4` with the caller's
  verified scopes and the Macus executors (see `Macus.MCP.execute/2`). After a
  switch to exOS (`Macus.MCP.Route`) it is `Macus.MCP.ExOS.execute/2`. A token
  from before a rollback runs host operations only.

  A tool runs only after the whole request has arrived, so this is where the
  connection's idle limit is raised to the call's own (`Macus.MCP.CallLimit`).
  A caller that stalls while sending its request never gets here.
  """

  use Macus.MCP.DexTool, tool: :execute_tool

  @impl TamaMCP.Tool
  def call(arguments, context) do
    connection = (context.assigns || %{})[:connection]
    :ok = MacusWeb.IdleTimeout.cover(connection, Macus.MCP.CallLimit.execute(arguments))

    case Macus.MCP.Route.of(context) do
      :direct -> Macus.MCP.execute(arguments, context)
      :exos -> Macus.MCP.ExOS.execute(arguments, context)
      :ended -> Macus.MCP.execute_ended(arguments, context)
      :unknown -> Macus.MCP.unavailable()
    end
    |> Macus.MCP.DexTool.respond()
  end
end
