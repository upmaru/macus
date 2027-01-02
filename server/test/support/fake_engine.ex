defmodule Macus.TestSupport.FakeEngine do
  @moduledoc """
  A scripted dockerd on loopback TCP, reached through
  `Macus.TestSupport.FakeEngine.Dialer` instead of an Incus exec. One
  request per connection. It answers:

    * `GET /_ping` and `GET /version` (also versioned): API 1.24 to 1.57;
    * `GET /v1.57/containers/json` and `POST /v1.57/containers/create`
      (echoing the decoded body, or never answering for the image `never`),
      and `GET /v1.57/containers/boom/json`, which ends the connection
      without an answer;
    * `POST /v1.57/exec/<id>/start` without `Upgrade`: a detached start
      (`200`, empty body);
    * quiet streams: `docker wait` and `docker logs -f` of the container
      `quiet`, `GET /events`, `POST /images/create` and `POST /images/load` send
      their head at once and then nothing for two seconds before the last line;
    * a late answer: `POST /images/prune` sends nothing at all for two seconds,
      then its whole response;
    * raw streams: `POST .../exec/<id>/start` or `.../attach` with
      `Upgrade: tcp`, and `POST /session` or `/grpc` with `Upgrade: h2c`.
      After the 101 every chunk read comes back as `"out:" <> chunk`; the
      caller's write EOF is answered with `"done\\n"` before the engine
      closes (TLS half-close end to end).

  Every request is reported to `observer` as `{:engine, method, path,
  body}`, and its headers as `{:engine_headers, path, headers}` (names
  lowercased, repeats kept in order).
  """

  @quiet_ms 2_000

  def start!(observer, responses \\ %{}) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    {:ok, port} = :inet.port(listener)
    acceptor = spawn(fn -> accept(listener, observer, responses) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)
    ExUnit.Callbacks.on_exit(fn -> Process.exit(acceptor, :kill) end)
    %{port: port}
  end

  @doc "The dialer for a running fake engine."
  def dialer(%{port: port}, observer \\ nil),
    do: {__MODULE__.Dialer, %{port: port, observer: observer}}

  defp accept(listener, observer, responses) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        pid = spawn(fn -> receive(do: (:go -> serve(socket, observer, responses))) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)
        accept(listener, observer, responses)

      {:error, _} ->
        :ok
    end
  end

  defp serve(socket, observer, responses) do
    with {:ok, head, rest} <- read_head(socket, ""),
         [request_line | lines] = String.split(head, "\r\n"),
         [method, target, "HTTP/1.1"] <- String.split(request_line, " ") do
      headers =
        for line <- lines, line != "" do
          [name, value] = String.split(line, ":", parts: 2)
          {String.downcase(name), String.trim(value)}
        end

      path = target |> String.split("?") |> hd()
      body = read_body(socket, headers, rest)
      send(observer, {:engine_headers, path, headers})
      send(observer, {:engine, method, path, body})

      case Map.fetch(responses, {method, target}) do
        {:ok, {status, reply}} -> json(socket, status, reply)
        :error -> respond(socket, method, path, headers, body)
      end
    end

    :gen_tcp.close(socket)
  end

  defp read_head(socket, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        {:ok, head, rest}

      [_] ->
        case :gen_tcp.recv(socket, 0, 5_000) do
          {:ok, data} -> read_head(socket, acc <> data)
          error -> error
        end
    end
  end

  defp read_body(socket, headers, rest) do
    case List.keyfind(headers, "content-length", 0) do
      {_, length} -> read_exact(socket, String.to_integer(length), rest)
      nil -> rest
    end
  end

  defp read_exact(_socket, length, acc) when byte_size(acc) >= length, do: acc

  defp read_exact(socket, length, acc) do
    {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
    read_exact(socket, length, acc <> data)
  end

  defp respond(socket, method, path, headers, body) do
    upgrade = List.keyfind(headers, "upgrade", 0)

    case {method, unversioned(path), upgrade} do
      {"GET", "/_ping", _} -> reply(socket, 200, "text/plain", "OK")
      {"HEAD", "/_ping", _} -> reply(socket, 200, "text/plain", "")
      {"GET", "/version", _} -> json(socket, 200, version())
      {"GET", "/containers/json", _} -> json(socket, 200, [%{"Id" => "abc", "Names" => ["/web"]}])
      {"POST", "/containers/create", _} -> create(socket, body)
      # An engine that fails after the dial: the connection ends unanswered.
      {"GET", "/containers/boom/json", _} -> :ok
      {"POST", "/exec/" <> _, nil} -> reply(socket, 200, nil, "")
      {"POST", "/containers/quiet/wait", _} -> quiet(socket, "", ~s({"StatusCode":0}\n))
      {"GET", "/containers/quiet/logs", _} -> quiet(socket, "first\n", "last\n")
      {"GET", "/events", _} -> quiet(socket, "", ~s({"Type":"container"}\n))
      {"POST", "/images/create", _} -> quiet(socket, ~s({"status":"1"}\n), ~s({"status":"2"}\n))
      {"POST", "/images/load", _} -> quiet(socket, ~s({"stream":"1"}\n), ~s({"stream":"2"}\n))
      {"POST", "/images/prune", _} -> late(socket, %{"SpaceReclaimed" => 42})
      {"POST", _path, {_, protocol}} -> raw(socket, protocol)
      _ -> json(socket, 404, %{"message" => "page not found"})
    end
  end

  # A stream that says nothing for `@quiet_ms` before it ends.
  defp quiet(socket, first, last) do
    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nApi-Version: 1.57\r\n" <>
          "Transfer-Encoding: chunked\r\n\r\n" <> chunk(first)
      )

    Process.sleep(@quiet_ms)
    :gen_tcp.send(socket, chunk(last) <> "0\r\n\r\n")
  end

  # An engine that works for `@quiet_ms` before the first byte of its answer.
  defp late(socket, body) do
    Process.sleep(@quiet_ms)
    json(socket, 200, body)
  end

  defp chunk(""), do: ""
  defp chunk(data), do: Integer.to_string(byte_size(data), 16) <> "\r\n" <> data <> "\r\n"

  defp unversioned(path) do
    case Regex.run(~r/\A\/v\d+\.\d+(\/.*)\z/, path) do
      [_, rest] -> rest
      nil -> path
    end
  end

  defp create(socket, body) do
    case created(body) do
      # Until the caller's end closes.
      %{"Echo" => %{"Image" => "never"}} -> :gen_tcp.recv(socket, 0)
      answer -> json(socket, 201, answer)
    end
  end

  defp created(""), do: %{"Id" => "def", "Warnings" => []}
  defp created(body), do: %{"Id" => "def", "Warnings" => [], "Echo" => Jason.decode!(body)}

  defp raw(socket, protocol) do
    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 101 UPGRADED\r\nConnection: Upgrade\r\nUpgrade: #{protocol}\r\n" <>
          "Api-Version: 1.57\r\n\r\n"
      )

    echo(socket)
  end

  defp echo(socket) do
    case :gen_tcp.recv(socket, 0, 30_000) do
      {:ok, data} ->
        :ok = :gen_tcp.send(socket, "out:" <> data)
        echo(socket)

      {:error, :closed} ->
        :gen_tcp.send(socket, "done\n")

      {:error, _} ->
        :ok
    end
  end

  defp version,
    do: %{"ApiVersion" => "1.57", "MinAPIVersion" => "1.24", "Version" => "29.10.0"}

  defp json(socket, status, body),
    do: reply(socket, status, "application/json", Jason.encode!(body))

  defp reply(socket, status, type, body) do
    type = if type, do: "Content-Type: #{type}\r\n", else: ""

    :gen_tcp.send(
      socket,
      "HTTP/1.1 #{status} #{reason(status)}\r\n#{type}Api-Version: 1.57\r\n" <>
        "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
    )
  end

  defp reason(200), do: "OK"
  defp reason(201), do: "Created"
  defp reason(404), do: "Not Found"

  defmodule Dialer do
    @moduledoc false
    @behaviour Opsmaru.Containers.Transport
    @behaviour Opsmaru.Containers.Transport.Stream

    alias Opsmaru.Containers.Transport.Stream

    @impl Opsmaru.Containers.Transport
    def dial(_target, %{port: port} = options, _deadline) do
      if options[:observer], do: Kernel.send(options[:observer], :engine_dial)

      case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000) do
        {:ok, socket} -> {:ok, %Stream{adapter: __MODULE__, handle: socket}}
        error -> error
      end
    end

    @impl Opsmaru.Containers.Transport.Stream
    def recv(socket, limit, deadline) do
      case Process.delete({__MODULE__, socket}) do
        rest when is_binary(rest) -> split(socket, rest, limit)
        nil -> read(socket, limit, deadline)
      end
    end

    defp read(socket, limit, deadline) do
      timeout = max(deadline - System.monotonic_time(:millisecond), 0)

      case :gen_tcp.recv(socket, 0, timeout) do
        {:ok, data} -> split(socket, data, limit)
        {:error, :closed} -> :eof
        error -> error
      end
    end

    # One reader per stream: bytes past `limit` wait for the next recv.
    defp split(_socket, data, limit) when byte_size(data) <= limit, do: {:ok, data}

    defp split(socket, data, limit) do
      <<head::binary-size(limit), rest::binary>> = data
      Process.put({__MODULE__, socket}, rest)
      {:ok, head}
    end

    @impl Opsmaru.Containers.Transport.Stream
    def send(socket, bytes, _deadline), do: :gen_tcp.send(socket, bytes)

    @impl Opsmaru.Containers.Transport.Stream
    def shutdown_write(socket, _deadline), do: :gen_tcp.shutdown(socket, :write)

    @impl Opsmaru.Containers.Transport.Stream
    def close(socket), do: :gen_tcp.close(socket)
  end
end
