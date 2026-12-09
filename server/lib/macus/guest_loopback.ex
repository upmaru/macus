defmodule Macus.GuestLoopback do
  @moduledoc false

  @socket_options [
    :binary,
    packet: :raw,
    active: false,
    exit_on_close: false,
    buffer: 16_384,
    send_timeout: 30_000,
    send_timeout_close: true
  ]

  # Port zero probes the transport. Positive ports select an IPv4 loopback
  # socket in the guest. The ACK is consumed before passing application bytes.
  def connect(path, port, deadline) do
    case :gen_tcp.connect(
           {:local, String.to_charlist(path)},
           0,
           @socket_options,
           remaining(deadline)
         ) do
      {:ok, socket} -> acknowledge(socket, port, deadline)
      {:error, _} -> {:error, :guest_loopback_unavailable}
    end
  end

  defp acknowledge(socket, port, deadline) do
    with :ok <- :gen_tcp.send(socket, <<port::16>>),
         {:ok, <<0>>} <- :gen_tcp.recv(socket, 1, remaining(deadline)) do
      {:ok, socket}
    else
      _ ->
        :gen_tcp.close(socket)
        {:error, :guest_loopback_unavailable}
    end
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
end
