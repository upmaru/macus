defmodule Macus.TestSupport.ExOSPassage do
  @moduledoc """
  Stands in for `exos-router`, the Caddy between a gateway and a real exOS core
  (`Macus.TestSupport.ExOSCore`). It is no evidence about the real router.

  As that one does, it asks core to admit each request (`GET /admission` with
  the original headers and `x-forwarded-*`), returns a refusal of core as it
  is, and sends an admitted request on once, with the `exos-*` headers that core
  answered. A WebSocket goes through it both ways. It serves one request for
  each connection, and never sends one again.

  It keeps every request that arrived, so that a test can count them. A test can
  also run something before a request is admitted (`before/3`), and cut the
  WebSockets off while other requests still pass (`live/2`).
  """

  use GenServer

  # The headers in which core names the verified caller, without `exos-`.
  @identity ~w(principal gateway scopes target journal-sequence assertion-id client-sha256
               gateway-key)

  @type request :: %{
          method: String.t(),
          path: String.t(),
          principal: String.t() | nil,
          scopes: [String.t()],
          body: binary(),
          live?: boolean()
        }

  @doc "Options: `:path`, where it listens, and `:core`, the socket of exOS core."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Every request that arrived, oldest first, whatever became of it."
  @spec requests(GenServer.server()) :: [request()]
  def requests(passage), do: passage |> GenServer.call(:requests) |> Enum.reverse()

  @doc "Runs `fun` once, before the next request that `match` is true for is admitted."
  @spec before(GenServer.server(), (request() -> boolean()), (-> term())) :: :ok
  def before(passage, match, fun), do: GenServer.call(passage, {:before, match, fun})

  @doc "With `:down` every WebSocket ends and no new one opens, until `:up`."
  @spec live(GenServer.server(), :up | :down) :: :ok
  def live(passage, state), do: GenServer.call(passage, {:live, state})

  @impl true
  def init(opts) do
    path = Keyword.fetch!(opts, :path)
    listen = [:binary, ip: {:local, path}, active: false, backlog: 64]
    {:ok, listener} = :gen_tcp.listen(0, listen)
    File.chmod!(path, 0o600)
    config = %{passage: self(), core: Keyword.fetch!(opts, :core)}
    spawn_link(fn -> accept(listener, config) end)
    {:ok, %{requests: [], hooks: [], live: :up, tunnels: []}}
  end

  @impl true
  def handle_call(:requests, _from, state), do: {:reply, state.requests, state}

  def handle_call({:before, match, fun}, _from, state),
    do: {:reply, :ok, %{state | hooks: state.hooks ++ [{match, fun}]}}

  def handle_call({:live, live}, _from, state) do
    if live == :down, do: for(pid <- state.tunnels, do: Process.exit(pid, :kill))
    {:reply, :ok, %{state | live: live, tunnels: []}}
  end

  def handle_call({:arrived, %{live?: true}}, _from, %{live: :down} = state),
    do: {:reply, :closed, state}

  def handle_call({:arrived, request}, {pid, _}, state) do
    tunnels = if request.live?, do: [pid | state.tunnels], else: state.tunnels
    state = %{state | requests: [request | state.requests], tunnels: tunnels}

    case Enum.split_while(state.hooks, fn {match, _} -> not match.(request) end) do
      {_, []} -> {:reply, {:pass, nil}, state}
      {others, [{_, fun} | rest]} -> {:reply, {:pass, fun}, %{state | hooks: others ++ rest}}
    end
  end

  defp accept(listener, config) do
    {:ok, socket} = :gen_tcp.accept(listener)
    pid = spawn(fn -> receive(do: (:go -> serve(socket, config))) end)
    :ok = :gen_tcp.controlling_process(socket, pid)
    send(pid, :go)
    accept(listener, config)
  end

  defp serve(socket, config) do
    with {:ok, head, rest} <- head(socket, ""),
         {:ok, body} <- body(socket, head.headers, rest),
         {:pass, hook} <- GenServer.call(config.passage, {:arrived, request(head, body)}) do
      if hook, do: hook.()
      forward(socket, head, body, config.core)
    end

    :gen_tcp.close(socket)
  end

  defp forward(socket, head, body, core) do
    case admit(head, core) do
      {:ok, identity} ->
        {:ok, upstream} = connect(core)
        headers = Enum.reject(head.headers, fn {name, _} -> ours?(name) end)
        :ok = :gen_tcp.send(upstream, [lines(head.line, headers ++ identity), body])
        relay(socket, upstream)

      {:refused, answer} ->
        :gen_tcp.send(socket, answer)

      :unavailable ->
        :gen_tcp.send(socket, unavailable())
    end
  end

  # What a caller says of itself never reaches core.
  defp ours?("x-forwarded-" <> _), do: true
  defp ours?("exos-" <> name), do: name in @identity
  defp ours?(_name), do: false

  defp admit(head, core) do
    [host] = for {"host", host} <- head.headers, do: host

    headers =
      Enum.reject(head.headers, fn {name, _} ->
        ours?(name) or name in ~w(connection content-length transfer-encoding)
      end) ++
        [
          {"x-forwarded-method", head.method},
          {"x-forwarded-host", host},
          {"x-forwarded-uri", head.path},
          {"connection", "close"}
        ]

    with {:ok, upstream} <- connect(core),
         :ok <- :gen_tcp.send(upstream, lines("GET /admission HTTP/1.1", headers)),
         {:ok, answer} <- all(upstream, "") do
      case String.split(answer, "\r\n\r\n", parts: 2) do
        ["HTTP/1.1 204" <> _ = answered, _] -> {:ok, identity(answered)}
        [_, _] -> {:refused, answer}
        _ -> :unavailable
      end
    else
      _ -> :unavailable
    end
  end

  defp identity(answered) do
    [_ | lines] = String.split(answered, "\r\n")
    for {"exos-" <> _, _} = header <- fields(lines), do: header
  end

  defp unavailable do
    body =
      ~s({"error":{"code":"exos_unavailable","message":"ExOS is not available","retryable":true}})

    [
      "HTTP/1.1 503 Service Unavailable\r\ncontent-type: application/json\r\n",
      "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n",
      body
    ]
  end

  # Until either side ends, whichever protocol they speak.
  defp relay(one, other) do
    for socket <- [one, other], do: :ok = :inet.setopts(socket, active: true)
    relaying(one, other)
  end

  defp relaying(one, other) do
    receive do
      {:tcp, ^one, data} -> pass(other, data) && relaying(one, other)
      {:tcp, ^other, data} -> pass(one, data) && relaying(one, other)
      {closed, _} when closed == :tcp_closed -> :gen_tcp.close(other)
      {:tcp_error, _, _} -> :gen_tcp.close(other)
    end
  end

  defp pass(socket, data), do: :gen_tcp.send(socket, data) == :ok

  defp connect(core), do: :gen_tcp.connect({:local, core}, 0, [:binary, active: false], 1_000)

  defp request(head, body) do
    claims = claims(head.headers)

    %{
      method: head.method,
      path: head.path,
      principal: claims["principal"],
      scopes: claims["scopes"] || [],
      body: body,
      live?: Enum.any?(head.headers, &match?({"upgrade", _}, &1))
    }
  end

  # Only to tell requests apart. Core verifies the assertion.
  defp claims(headers) do
    case for({"exos-assertion", "v1." <> signed} <- headers, do: signed) do
      [signed] ->
        [payload, _signature] = String.split(signed, ".")
        payload |> Base.url_decode64!(padding: false) |> Jason.decode!()

      _ ->
        %{}
    end
  end

  defp head(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        [line | lines] = String.split(head, "\r\n")
        [method, path, "HTTP/1.1"] = String.split(line, " ")
        {:ok, %{line: line, method: method, path: path, headers: fields(lines)}, rest}

      [_] ->
        with {:ok, data} <- :gen_tcp.recv(socket, 0, 60_000), do: head(socket, buffer <> data)
    end
  end

  defp fields(lines) do
    for line <- lines do
      [name, value] = String.split(line, ":", parts: 2)
      {String.downcase(name), String.trim(value)}
    end
  end

  defp body(socket, headers, read) do
    case for({"content-length", length} <- headers, do: String.to_integer(length)) do
      [length] when byte_size(read) < length ->
        with {:ok, more} <- :gen_tcp.recv(socket, length - byte_size(read), 60_000),
             do: {:ok, read <> more}

      _ ->
        {:ok, read}
    end
  end

  defp all(socket, read) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, data} ->
        all(socket, read <> data)

      {:error, _} ->
        :gen_tcp.close(socket)
        {:ok, read}
    end
  end

  defp lines(line, headers),
    do: [line, "\r\n", for({name, value} <- headers, do: [name, ": ", value, "\r\n"]), "\r\n"]
end
