defmodule MacusWeb.MCP do
  @moduledoc """
  Mounts the TamaMCP Streamable HTTP transport at exactly `/mcp`.

  The router forwards `/mcp` here; any longer path is not found, so the
  server has one MCP endpoint. The transport reads and bounds its own body
  (1 MiB), authenticates every request with `Macus.MCP.Authorization` and
  serves `Macus.MCP.Server`, or `Macus.MCP.ExOSServer` after a switch to exOS
  (`Macus.MCP.Route`). No task store, runner or notification adapter
  is configured, so no task or subscription capability is advertised.

  An authenticated request is registered with `Macus.Auth.Streams` for its
  duration, so revoking or expiring its credential terminates it (and the
  tool call it is running) within the documented bound.

  `Macus.MCP.CallLimit` ends a tool call that takes too long. The transport's
  own limit is longer than any call, and `Macus.MCP.Tools.Execute` raises the
  connection's idle limit once a call runs, so neither ends a command that is
  still allowed to run.

  The transport runtime of a server is built and validated once, on first use,
  rather than at router compile time.
  """

  @behaviour Plug

  import Plug.Conn

  alias Macus.MCP.CallLimit
  alias TamaMCP.Transport.StreamableHTTP.Plug, as: Transport

  # The call's own limit is to answer first.
  @transport_ms CallLimit.longest() + 5_000

  @options [
    authorization: Macus.MCP.Authorization,
    cache: Macus.MCP.Cache,
    telemetry_prefix: [:macus, :mcp],
    limits: %{request_timeout_ms: @transport_ms}
  ]

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{path_info: []} = conn, _opts) do
    Transport.call(conn, runtime(server(Macus.MCP.Route.current())))
  after
    # The request is over: its credential no longer has a stream here.
    Macus.Auth.Streams.unregister()
  end

  def call(conn, _opts) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, ~s({"errors":{"detail":"Not Found"}}))
    |> halt()
  end

  # On an unknown route the tools refuse to run anything.
  defp server(:exos), do: Macus.MCP.ExOSServer
  defp server(_route), do: Macus.MCP.Server

  @doc "The validated transport runtime of a server."
  def runtime(server \\ Macus.MCP.Server) do
    case :persistent_term.get({__MODULE__, server}, nil) do
      nil ->
        runtime = Transport.init([server: server] ++ @options)
        :persistent_term.put({__MODULE__, server}, runtime)
        runtime

      runtime ->
        runtime
    end
  end
end
