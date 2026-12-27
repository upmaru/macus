defmodule Macus.TestSupport.ExOSRouter do
  @moduledoc """
  A fixture `exos-router` on a private Unix socket. It reads the raw bytes of
  each request, admits it from its headers as exOS does, verifies the body and
  trailers a provider would, and refuses an assertion it has already seen.

  `requests/1` returns every request that reached it, admitted or not, so a
  test can count what was sent. The `:handler` option answers verified
  requests:

    * `{status, headers, body}`, a complete response;
    * `{:raw, fun}`, which writes to the socket itself;
    * `:close`, no answer at all.

  With `admit: false` the handler gets the request before anything is read of
  its body or checked.
  """

  use GenServer

  alias Macus.TestSupport.ExOSVerifier

  @statuses %{"unknown_route" => 404, "body_integrity" => 403, "host_not_routed" => 403}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  def requests(router), do: router |> GenServer.call(:requests) |> Enum.reverse()

  @doc "The requests that were admitted and complete, with `:claims` and `:body`."
  def verified(router), do: router |> GenServer.call(:verified) |> Enum.reverse()

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    path = Keyword.fetch!(opts, :path)

    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        ip: {:local, String.to_charlist(path)},
        active: false,
        backlog: 64
      ])

    File.chmod!(path, 0o600)
    router = self()
    seed = Keyword.fetch!(opts, :seed)
    config = %{seed: seed, router: router, admit: Keyword.get(opts, :admit, true)}
    spawn_link(fn -> accept(listener, Map.put(config, :handler, opts[:handler] || (&ok/1))) end)
    {:ok, %{requests: [], verified: [], used: MapSet.new()}}
  end

  @impl true
  def handle_call(:requests, _from, state), do: {:reply, state.requests, state}

  def handle_call(:verified, _from, state), do: {:reply, state.verified, state}

  def handle_call({:verified, request}, _from, state),
    do: {:reply, :ok, %{state | verified: [request | state.verified]}}

  def handle_call({:record, request}, _from, state),
    do: {:reply, :ok, %{state | requests: [request | state.requests]}}

  def handle_call({:claim, id}, _from, state) do
    if MapSet.member?(state.used, id),
      do: {:reply, {:error, "assertion_replayed"}, state},
      else: {:reply, :ok, %{state | used: MapSet.put(state.used, id)}}
  end

  @impl true
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  defp ok(_request), do: {200, [], "ok"}

  defp accept(listener, config) do
    {:ok, socket} = :gen_tcp.accept(listener)

    # Linked, so that a handler that never returns ends with the router.
    pid =
      spawn(fn ->
        Process.link(config.router)
        receive(do: (:go -> serve(socket, config)))
      end)

    :ok = :gen_tcp.controlling_process(socket, pid)
    send(pid, :go)
    accept(listener, config)
  end

  defp serve(socket, config) do
    case head(socket, "") do
      {:ok, request, rest} ->
        :ok = GenServer.call(config.router, {:record, request})
        admitted(socket, request, rest, config)

      :closed ->
        :ok = GenServer.call(config.router, {:record, :no_request})
    end

    :gen_tcp.close(socket)
  end

  defp admitted(socket, request, rest, %{admit: false} = config),
    do: answer(socket, config.handler.(Map.put(request, :rest, rest)))

  defp admitted(socket, request, rest, config) do
    with {:ok, claims} <- ExOSVerifier.admit(config.seed, request, System.os_time(:millisecond)),
         :ok <- GenServer.call(config.router, {:claim, claims["id"]}),
         {:ok, body, trailers} <- body(socket, request.headers, rest),
         :ok <- ExOSVerifier.body(config.seed, claims, request.headers, body, trailers) do
      request = Map.merge(request, %{claims: claims, body: body, trailers: trailers})
      :ok = GenServer.call(config.router, {:verified, request})
      answer(socket, config.handler.(request))
    else
      :closed -> :ok
      {:error, code} -> refuse(socket, code)
    end
  end

  defp refuse(socket, {code, detail}), do: refuse(socket, code, %{"field" => detail})
  defp refuse(socket, code), do: refuse(socket, code, %{})

  defp refuse(socket, code, detail) do
    status = Map.get(@statuses, code, if(detail == %{}, do: 401, else: 403))
    error = Map.merge(%{"code" => code, "message" => code, "retryable" => false}, detail)
    body = Jason.encode!(%{"error" => error})
    answer(socket, {status, [{"content-type", "application/json"}], body})
  end

  defp answer(_socket, :close), do: :ok
  defp answer(socket, {:raw, fun}), do: fun.(socket)

  defp answer(socket, {status, headers, body}) do
    headers = headers ++ [{"content-length", Integer.to_string(byte_size(body))}]
    lines = for {name, value} <- headers, do: [name, ": ", value, "\r\n"]
    :gen_tcp.send(socket, ["HTTP/1.1 #{status} Fixture\r\n", lines, "\r\n", body])
  end

  defp head(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        [line | lines] = String.split(head, "\r\n")
        [method, path, "HTTP/1.1"] = String.split(line, " ")
        headers = fields(lines)
        [host] = for {"host", host} <- headers, do: host
        request = %{method: method, path: path, host: host, headers: headers, raw: head}
        {:ok, request, rest}

      [_] ->
        with {:ok, bytes} <- receive_more(socket), do: head(socket, buffer <> bytes)
    end
  end

  defp fields(lines) do
    for line <- lines do
      [name, value] = String.split(line, ":", parts: 2)
      {String.downcase(name), String.trim_leading(value, " ")}
    end
  end

  @doc "Reads a complete body with its framing. `:closed` when it never ends."
  def body(socket, headers, rest) do
    cond do
      {"transfer-encoding", "chunked"} in headers ->
        chunks(socket, rest, [])

      length = headers |> Map.new() |> Map.get("content-length") ->
        with {:ok, body, _} <- exactly(socket, rest, String.to_integer(length)),
             do: {:ok, body, %{}}

      true ->
        {:ok, "", %{}}
    end
  end

  defp chunks(socket, buffer, read) do
    with {:ok, line, rest} <- line(socket, buffer) do
      case String.to_integer(line, 16) do
        0 ->
          with {:ok, trailers} <- trailers(socket, rest, []),
               do: {:ok, IO.iodata_to_binary(read), Map.new(fields(trailers))}

        size ->
          with {:ok, <<chunk::binary-size(size), "\r\n">>, rest} <-
                 exactly(socket, rest, size + 2),
               do: chunks(socket, rest, [read, chunk])
      end
    end
  end

  defp trailers(socket, buffer, lines) do
    case line(socket, buffer) do
      {:ok, "", _rest} -> {:ok, Enum.reverse(lines)}
      {:ok, line, rest} -> trailers(socket, rest, [line | lines])
      :closed -> :closed
    end
  end

  defp line(socket, buffer) do
    case :binary.split(buffer, "\r\n") do
      [line, rest] ->
        {:ok, line, rest}

      [_] ->
        with {:ok, bytes} <- receive_more(socket), do: line(socket, buffer <> bytes)
    end
  end

  defp exactly(socket, buffer, size) do
    case buffer do
      <<bytes::binary-size(size), rest::binary>> ->
        {:ok, bytes, rest}

      _ ->
        with {:ok, bytes} <- receive_more(socket), do: exactly(socket, buffer <> bytes, size)
    end
  end

  defp receive_more(socket) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, _} -> :closed
    end
  end
end
