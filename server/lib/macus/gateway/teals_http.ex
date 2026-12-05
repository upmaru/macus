defmodule Macus.Gateway.TealsHttp do
  @moduledoc """
  A Cowboy stream handler that keeps half-close for raw tunnels only, on the
  gateway's `teals` listener. It goes after `Teals.Cowboy.StreamHandler`:

      stream_handlers: [Teals.Cowboy.StreamHandler, Macus.Gateway.TealsHttp, :cowboy_stream_h]

  `teals` keeps half-close by default, so a client's `close_notify` ends
  only its own direction and the owner gets `{:teals_read_closed, socket}`.
  Cowboy's HTTP/1.1 loop does not know that message: it logs it as stray and
  keeps an idle keep-alive connection open until its own timeout, without
  answering the `close_notify`. A client that closes with OTP `:ssl` then
  waits up to 5 s for the reply, so every one-shot request through the
  gateway took about 5 s.

  This handler sets `half_close: false` when a request arrives, so for
  ordinary HTTP the peer's `close_notify` ends the connection as it does on
  `:ssl` (`teals` answers it and Cowboy gets `{:teals_closed, socket}`),
  including on an idle keep-alive connection after the response. A switch
  to a raw tunnel (Docker attach, exec and BuildKit, native SFTP and NBD)
  sets `half_close: true` again before Cowboy sends its 101, so the
  client's write EOF reaches the backend while output keeps flowing back.
  WebSockets are left to `Teals.Cowboy.StreamHandler`, which turns
  half-close off for them.
  """

  @behaviour :cowboy_stream

  alias Teals.Socket

  defstruct [:next, :socket]

  @impl true
  def init(stream_id, req, opts) do
    socket =
      case Teals.Ranch.connection() do
        {%Socket{} = socket, _cert} ->
          _ = Teals.setopts(socket, half_close: false)
          socket

        _ ->
          nil
      end

    {commands, next} = :cowboy_stream.init(stream_id, req, opts)
    state = %__MODULE__{next: next, socket: socket}
    {commands(commands, state), state}
  end

  @impl true
  def data(stream_id, fin, data, %__MODULE__{next: next} = state) do
    {commands, next} = :cowboy_stream.data(stream_id, fin, data, next)
    state = %{state | next: next}
    {commands(commands, state), state}
  end

  @impl true
  def info(stream_id, info, %__MODULE__{next: next} = state) do
    {commands, next} = :cowboy_stream.info(stream_id, info, next)
    state = %{state | next: next}
    {commands(commands, state), state}
  end

  @impl true
  def terminate(stream_id, reason, %__MODULE__{next: next}),
    do: :cowboy_stream.terminate(stream_id, reason, next)

  @impl true
  def early_error(stream_id, reason, partial_req, resp, opts),
    do: :cowboy_stream.early_error(stream_id, reason, partial_req, resp, opts)

  # Cowboy runs a switch_protocol command after the handlers have returned,
  # so the option is set before the 101 and the takeover.
  defp commands(commands, %__MODULE__{socket: %Socket{} = socket}) do
    if Enum.any?(commands, &raw_switch?/1),
      do: Teals.setopts(socket, half_close: true)

    commands
  end

  defp commands(commands, _state), do: commands

  defp raw_switch?({:switch_protocol, _headers, module, _state}),
    do: module != :cowboy_websocket

  defp raw_switch?(_command), do: false
end
