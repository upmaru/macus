defmodule Macus.Gateway.DockerIdle do
  @moduledoc """
  A Cowboy stream handler that lets an admitted Docker request stay silent
  for longer than the listener's idle limit, on the gateway's `teals`
  listener.

  Cowboy closes an HTTP/1.1 connection after 60 s without a byte in either
  direction. `docker wait`, `docker logs -f`, `docker events` and a slow
  image pull or load can say nothing for longer than that while they work.
  They already have a deadline of their own
  (`Macus.Docker.http_stream_timeout/0`), which is to end them instead.

  `MacusWeb.Docker` calls `cover/2` for each request it admits. The longer
  limit starts once the request's body has arrived in full, so a caller that
  stalls while sending its request is still closed at the listener's limit.
  It holds for that request only: Cowboy drops it with the stream. A caller
  that disconnects is still noticed at once.
  """

  @behaviour :cowboy_stream

  # The request's own deadline is to answer first.
  @margin 30_000

  defstruct [:next, :limit, :receiving]

  @doc "Lets the current request stay silent for `timeout_ms`, and a margin."
  @spec cover(Plug.Conn.t(), pos_integer()) :: :ok
  def cover(%Plug.Conn{adapter: {Plug.Cowboy.Conn, req}}, timeout_ms),
    do: :cowboy_req.cast({__MODULE__, timeout_ms + @margin}, req)

  # Not on a Cowboy connection (`Plug.Test`).
  def cover(%Plug.Conn{}, _timeout_ms), do: :ok

  @impl true
  def init(stream_id, req, opts) do
    {commands, next} = :cowboy_stream.init(stream_id, req, opts)
    {commands, %__MODULE__{next: next, receiving: :cowboy_req.has_body(req)}}
  end

  @impl true
  def data(stream_id, fin, data, %__MODULE__{next: next} = state) do
    {commands, next} = :cowboy_stream.data(stream_id, fin, data, next)
    state = %{state | next: next, receiving: state.receiving and fin == :nofin}
    {if(fin == :fin, do: raise_limit(state), else: []) ++ commands, state}
  end

  @impl true
  def info(_stream_id, {__MODULE__, limit}, %__MODULE__{} = state) do
    state = %{state | limit: limit}
    {raise_limit(state), state}
  end

  def info(stream_id, info, %__MODULE__{next: next} = state) do
    {commands, next} = :cowboy_stream.info(stream_id, info, next)
    {commands, %{state | next: next}}
  end

  @impl true
  def terminate(stream_id, reason, %__MODULE__{next: next}),
    do: :cowboy_stream.terminate(stream_id, reason, next)

  @impl true
  def early_error(stream_id, reason, partial_req, resp, opts),
    do: :cowboy_stream.early_error(stream_id, reason, partial_req, resp, opts)

  defp raise_limit(%__MODULE__{limit: limit, receiving: false}) when is_integer(limit),
    do: [{:set_options, %{idle_timeout: limit}}]

  defp raise_limit(_state), do: []
end
