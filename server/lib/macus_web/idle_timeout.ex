defmodule MacusWeb.IdleTimeout do
  @moduledoc """
  Keeps a request's connection open while its answer is being prepared.

  Cowboy closes an HTTP/1.1 connection that has received nothing for its
  `idle_timeout` (60 s by default), even while a request on it is still
  running. A caller waiting for a slow answer sends nothing, so without this
  a runtime upgrade would lose its connection after a minute and report a
  failure although it goes on and finishes.

  Call `cover/2` once the request's body has been read, just before the slow
  work. It changes the current request only: Cowboy restores the listener's
  timeout for the next one, and a caller that stalls while sending its
  request is still closed. A caller that disconnects is still noticed.
  """

  # Cowboy's own default, never shortened here.
  @default 60_000
  # The work's own deadline is to answer first.
  @margin 30_000

  @typedoc "Names a request on its Cowboy connection, and holds none of its content."
  @type connection :: %{pid: pid(), streamid: term()} | nil

  @doc """
  The request's connection, for a process that calls `cover/2` without the
  `Plug.Conn`. It is nil when there is no Cowboy connection (`Plug.Test`).
  """
  @spec connection(Plug.Conn.t()) :: connection()
  def connection(%Plug.Conn{adapter: {Plug.Cowboy.Conn, req}}),
    do: Map.take(req, [:pid, :streamid])

  def connection(%Plug.Conn{}), do: nil

  @doc "Lets the current request run for `timeout_ms`, and a margin to answer."
  @spec cover(Plug.Conn.t() | connection(), pos_integer()) :: :ok
  def cover(%Plug.Conn{} = conn, timeout_ms), do: conn |> connection() |> cover(timeout_ms)
  def cover(nil, _timeout_ms), do: :ok

  def cover(%{pid: _, streamid: _} = request, timeout_ms) do
    idle = max(timeout_ms + @margin, @default)
    :cowboy_req.cast({:set_options, %{idle_timeout: idle}}, request)
  end
end
