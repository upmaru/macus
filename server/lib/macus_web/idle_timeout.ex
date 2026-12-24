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

  @doc "Lets the current request run for `timeout_ms`, and a margin to answer."
  @spec cover(Plug.Conn.t(), pos_integer()) :: :ok
  def cover(%Plug.Conn{adapter: {Plug.Cowboy.Conn, req}}, timeout_ms) do
    idle = max(timeout_ms + @margin, @default)
    :cowboy_req.cast({:set_options, %{idle_timeout: idle}}, req)
  end

  # Not on a Cowboy connection (`Plug.Test`).
  def cover(%Plug.Conn{}, _timeout_ms), do: :ok
end
