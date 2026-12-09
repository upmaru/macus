defmodule Macus.Docker.Forwarding.Relay do
  @moduledoc false

  @behaviour Opsmaru.Containers.Transport.Stream
  alias Opsmaru.Containers.Docker.RawTunnel
  alias Opsmaru.Containers.Transport.Stream

  @open_timeout 5_000
  @lifetime 3_600_000

  def await_socket(source, context, claim, notify) do
    receive do
      {:forward_socket, socket} -> run(socket, source, context, claim, notify)
    after
      @open_timeout -> :ok
    end
  end

  defp run(socket, source, context, claim, notify) do
    frontend = %Stream{adapter: __MODULE__, handle: socket}

    case source.dial(context, claim, now() + @open_timeout) do
      {:ok, upstream} ->
        RawTunnel.run(frontend, upstream,
          deadline: now() + @lifetime,
          request_tail: "",
          response_tail: ""
        )

      {:error, reason} ->
        notify.(reason)
    end
  after
    :gen_tcp.close(socket)
  end

  @impl true
  def recv(socket, limit, deadline) do
    # These sockets use packet: :raw with an inet driver buffer smaller than
    # either relay pump's read size. Length zero reads what is available.
    case :gen_tcp.recv(socket, 0, max(deadline - now(), 0)) do
      {:ok, data} when byte_size(data) <= limit -> {:ok, data}
      {:error, :closed} -> :eof
      {:error, :timeout} -> {:error, :deadline}
      _ -> {:error, :socket_read}
    end
  end

  @impl true
  def send(socket, data, deadline) do
    if now() < deadline, do: :gen_tcp.send(socket, data), else: {:error, :deadline}
  end

  @impl true
  def shutdown_write(socket, _deadline), do: :gen_tcp.shutdown(socket, :write)

  @impl true
  def close(socket), do: :gen_tcp.close(socket)

  defp now, do: System.monotonic_time(:millisecond)
end
