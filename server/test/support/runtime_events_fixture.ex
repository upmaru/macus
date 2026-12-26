defmodule Macus.TestSupport.RuntimeEventsFixture do
  @moduledoc """
  A `runtime.sock` serving `GET /runtime/events` as the Swift daemon
  does: a chunked NDJSON response that stays open. The test writes status
  lines (`status/2`), keep-alives (`keep_alive/1`), raw bytes (`raw/2`),
  ends every open stream as a stopping daemon would (`drop/1`), and counts
  the streams it holds (`streams/1`). With `refuse: true` each request is
  answered 503, as at the reader bound. Every other path is a 404. Like the
  daemon, it outlives a reader that leaves at any point.
  """

  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "A full status line with these fields over a stopped runtime's."
  def line(fields \\ %{}) do
    Map.merge(
      %{
        "api_version" => 1,
        "schema_version" => 1,
        "state" => "stopped",
        "ready" => false,
        "elapsed_seconds" => 0,
        "expected_reboot" => false,
        "incus_access" => "closed"
      },
      fields
    )
  end

  def status(pid, fields), do: raw(pid, Jason.encode!(line(fields)) <> "\n")
  def keep_alive(pid), do: raw(pid, "\n")
  def raw(pid, bytes), do: GenServer.call(pid, {:raw, bytes})
  def drop(pid), do: GenServer.call(pid, :drop)
  def streams(pid), do: GenServer.call(pid, :streams)
  def requests(pid), do: GenServer.call(pid, :requests)

  @impl true
  def init(opts) do
    path = Keyword.fetch!(opts, :path)

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {:local, String.to_charlist(path)}, active: false])

    File.chmod!(path, 0o600)
    owner = self()
    acceptor = spawn_link(fn -> accept(listener, owner) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)

    {:ok,
     %{
       path: path,
       listener: listener,
       refuse: Keyword.get(opts, :refuse, false),
       streams: [],
       requests: []
     }}
  end

  defp accept(listener, owner) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        :ok = :gen_tcp.controlling_process(socket, owner)
        send(owner, {:accepted, socket})
        accept(listener, owner)

      {:error, _} ->
        :ok
    end
  end

  @impl true
  def handle_info({:accepted, socket}, state) do
    case read_head(socket, "") do
      {:ok, request} -> answer(socket, request, state)
      # The reader left before it finished asking.
      {:error, :closed} -> {:noreply, state}
    end
  end

  defp answer(socket, request, state) do
    [line | _] = String.split(request, "\r\n")
    state = %{state | requests: [line | state.requests]}

    cond do
      line != "GET /runtime/events HTTP/1.1" ->
        body = ~s({"error":{"code":"not_found","message":"Unknown runtime route"}})
        respond(socket, 404, body)
        {:noreply, state}

      state.refuse ->
        body = ~s({"error":{"code":"unavailable","message":"Too many runtime event readers"}})
        respond(socket, 503, body)
        {:noreply, state}

      true ->
        head =
          "HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\n" <>
            "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n"

        case :gen_tcp.send(socket, head) do
          :ok -> {:noreply, %{state | streams: [socket | state.streams]}}
          # The reader left before it was answered.
          {:error, :closed} -> {:noreply, state}
        end
    end
  end

  @impl true
  def handle_call({:raw, bytes}, _from, state) do
    chunk = Integer.to_string(byte_size(bytes), 16) <> "\r\n" <> bytes <> "\r\n"
    streams = Enum.filter(state.streams, &(:gen_tcp.send(&1, chunk) == :ok))
    {:reply, length(streams), %{state | streams: streams}}
  end

  def handle_call(:drop, _from, state) do
    Enum.each(state.streams, &:gen_tcp.close/1)
    {:reply, :ok, %{state | streams: []}}
  end

  def handle_call(:streams, _from, state) do
    # A reader that has gone is found by its closed socket.
    streams = Enum.filter(state.streams, &open?/1)
    {:reply, length(streams), %{state | streams: streams}}
  end

  def handle_call(:requests, _from, state), do: {:reply, Enum.reverse(state.requests), state}

  @impl true
  def terminate(_reason, state) do
    :gen_tcp.close(state.listener)
    File.rm(state.path)
  end

  defp read_head(socket, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      with {:ok, data} <- :gen_tcp.recv(socket, 0, 5_000), do: read_head(socket, acc <> data)
    end
  end

  defp respond(socket, status, body) do
    reason = if status == 404, do: "Not Found", else: "Service Unavailable"

    :gen_tcp.send(
      socket,
      "HTTP/1.1 #{status} #{reason}\r\nContent-Type: application/json\r\n" <>
        "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
    )

    :gen_tcp.close(socket)
  end

  defp open?(socket) do
    case :gen_tcp.recv(socket, 0, 0) do
      {:error, :timeout} -> true
      {:ok, _} -> true
      {:error, _} -> false
    end
  end
end
