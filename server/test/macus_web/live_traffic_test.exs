defmodule MacusWeb.LiveTrafficTest do
  # The /live socket beside relayed gateway traffic, behind Macus.Gateway's
  # own TLS listener: client events refused on every channel (task 2.7),
  # a stalled subscriber that delays neither relayed exchanges nor other
  # subscribers (task 2.8), and a stalled access subscriber that is
  # disconnected while exchanges and the log continue (task 2.10). The
  # listener, trust, observers, access records and PubSub are global.
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias Macus.Live.Observers
  alias Macus.MCP.IncusHost
  alias Macus.Proxy.Trust

  alias Macus.TestSupport.{
    AuthFixtures,
    DexFixtures,
    ExOSChannels,
    IncusBackend,
    LiveClient,
    NativeBackend,
    RuntimeEventsFixture,
    TLSIdentity
  }

  @revision String.duplicate("ab12", 10)

  @instance %{
    "name" => "c1",
    "project" => "default",
    "type" => "container",
    "status" => "Running",
    "config" => %{}
  }

  @open %{"state" => "ready", "ready" => true, "phase" => "ready", "incus_access" => "open"}

  # Every channel the live socket routes to, and how a client joins it.
  # A channel module missing here fails "every channel is covered".
  @channels %{
    MacusWeb.RuntimeChannel => "runtime",
    MacusWeb.InstancesChannel => "instances",
    MacusWeb.InstanceChannel => "instance:default:c1",
    MacusWeb.AccessChannel => "access",
    MacusWeb.ActivityChannel => "activity:vz-1"
  }

  setup context do
    wait_until(fn -> Macus.Live.Sockets.count() == 0 end)
    kill_observers()
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state_dir, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(state_dir, uid)
    {:ok, state} = Macus.Configuration.new(state_dir)
    certs = Path.join(root, "certs")
    File.mkdir!(certs)
    File.chmod!(certs, 0o700)

    saved =
      for key <- [Macus.Build, Macus.Proxy, Macus.MCP.ExOS, IncusHost],
          do: {key, Application.fetch_env(:macus, key)}

    Application.put_env(:macus, Macus.Build, revision: @revision)

    Application.put_env(:macus, Macus.Proxy,
      api_extensions: ["certificate_update", "instances", "instance_nbd"]
    )

    Application.put_env(:macus, IncusHost,
      owner_uid: uid,
      owner_key: "owner-key",
      ready: {__MODULE__, :ready?, []}
    )

    on_exit(fn ->
      kill_observers()
      for {key, value} <- saved, do: restore(key, value)
      Macus.Gateway.clear_current()
    end)

    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    transport = Map.get(context, :transport, "teals")
    path = Path.join(Macus.Configuration.gateway_dir(state), "gateway.json")

    File.write!(
      path,
      Jason.encode!(%{"schema_version" => 1, "port" => port, "transport" => transport})
    )

    File.chmod!(path, 0o600)

    {:ok, gateway} =
      Macus.Gateway.prepare(
        state: state,
        uid: uid,
        expected_revision: @revision,
        now: DateTime.utc_now()
      )

    start_supervised!(Macus.Gateway.listener(gateway))
    start_supervised!({Macus.Gateway.Publisher, gateway})
    Macus.Gateway.put_current(gateway)

    incus = TLSIdentity.self_signed(certs, "incus")
    other = TLSIdentity.self_signed(certs, "other")
    guest = TLSIdentity.self_signed(certs, "guest", "incus-guest")
    trust!(state, [incus, other])

    {token, record} = AuthFixtures.token!(["runtime.read"])

    # The owner-local credential `macus start` prepares.
    {local_token, local_record} =
      AuthFixtures.token!(["runtime.read", "runtime.write", "runtime.delete"],
        principal: "macus-local-cli"
      )

    AuthFixtures.store!(state_dir, [record, local_record])

    # incus.sock: HTTP and WebSockets go to the Incus fixture, raw upgrades
    # to the opaque-byte fixture, chosen by each connection's first request.
    sock = Macus.Configuration.incus_socket(state)
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    IncusBackend.start!(sock <> ".http", self(),
      guest_pem: guest.pem,
      extensions: ["certificate_update", "instances", "instance_nbd", "instance_all_projects"],
      events: :quiet,
      script: &script(counter, &1)
    )

    initial = <<0, 255, 128, 13, 10>>

    start_supervised!(
      {NativeBackend,
       %{path: sock <> ".raw", protocol: "sftp", observer: self(), initial: initial}}
    )

    route!(sock, sock <> ".http", sock <> ".raw")

    daemon =
      start_supervised!({RuntimeEventsFixture, path: Macus.Configuration.runtime_socket(state)})

    %{
      port: port,
      pin: gateway.certificate.der,
      incus: incus,
      other: other,
      token: token,
      local_token: local_token,
      daemon: daemon,
      initial: initial,
      state_dir: state_dir,
      uid: uid
    }
  end

  def ready?, do: true

  defp script(_counter, %{method: "GET", path: "/1.0/instances", qs: qs}) do
    if qs =~ "all-projects=true", do: {:sync, [@instance]}
  end

  defp script(counter, %{method: "POST", path: "/1.0/instances/c1/exec"}) do
    n = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})
    id = "e3000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")

    {:async,
     %{
       "id" => id,
       "class" => "websocket",
       "description" => "Executing command",
       "created_at" => "2026-12-07T00:00:00Z",
       "updated_at" => "2026-12-07T00:00:00Z",
       "status" => "Running",
       "status_code" => 103,
       "resources" => %{},
       "metadata" => %{"fds" => %{"0" => "s0", "1" => "s1", "2" => "s2", "control" => "sc"}},
       "may_cancel" => false,
       "err" => "",
       "location" => "none"
     }}
  end

  defp script(_counter, _request), do: nil

  defp restore(key, {:ok, value}), do: Application.put_env(:macus, key, value)
  defp restore(key, :error), do: Application.delete_env(:macus, key)

  defp kill_observers do
    for source <- [
          Macus.Live.Activity,
          Macus.Live.Instance,
          Macus.Live.Instances,
          Macus.Live.Runtime
        ],
        pid <- Registry.select(Observers.Registry, [{{{source, :_}, :"$1", :_}, [], [:"$1"]}]) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  defp trust!(state, identities) do
    now = DateTime.utc_now()

    for {scope, list} <- [{"incus", identities}, {"docker", []}] do
      entries = for %{der: der} <- list, do: Trust.entry(der, "fixture", "", now, scope)
      path = Trust.path(state, scope)
      tmp = path <> ".tmp"
      File.write!(tmp, Jason.encode!(%{"schema_version" => 1, "certificates" => entries}))
      File.chmod!(tmp, 0o600)
      File.rename!(tmp, path)
    end
  end

  # A splice in front of the two fixtures.
  defp route!(path, http, raw) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {:local, String.to_charlist(path)}])

    File.chmod!(path, 0o600)
    acceptor = spawn(fn -> route_loop(listener, http, raw) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)

    on_exit(fn ->
      Process.exit(acceptor, :kill)
      File.rm(path)
    end)
  end

  defp route_loop(listener, http, raw) do
    case :gen_tcp.accept(listener) do
      {:ok, client} ->
        pid = spawn(fn -> receive(do: (:go -> route_one(client, http, raw))) end)
        :ok = :gen_tcp.controlling_process(client, pid)
        send(pid, :go)
        route_loop(listener, http, raw)

      {:error, _} ->
        :ok
    end
  end

  defp route_one(client, http, raw) do
    with {:ok, first} <- :gen_tcp.recv(client, 0, 5_000) do
      target = if first =~ ~r/\r\nupgrade: sftp\r\n/i, do: raw, else: http

      {:ok, upstream} =
        :gen_tcp.connect({:local, String.to_charlist(target)}, 0, [:binary, active: false])

      :ok = :gen_tcp.send(upstream, first)
      spawn(fn -> pipe(client, upstream) end)
      pipe(upstream, client)
    end
  end

  defp pipe(from, to) do
    case :gen_tcp.recv(from, 0) do
      {:ok, data} ->
        :gen_tcp.send(to, data)
        pipe(from, to)

      {:error, _} ->
        :gen_tcp.shutdown(to, :write)
    end
  end

  defp wait_until(check, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 5_000

    cond do
      check.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met")

      true ->
        Process.sleep(10)
        wait_until(check, deadline)
    end
  end

  defp live(context, opts) do
    {:ok, ws} = LiveClient.connect(context.port, context.pin, opts)
    ws
  end

  defp open(context) do
    wait_until(fn -> RuntimeEventsFixture.streams(context.daemon) == 1 end)
    RuntimeEventsFixture.status(context.daemon, @open)
  end

  defp stdout do
    assert_receive {:incus_channel_pid, "e3" <> _, "s1", stdout}, 5_000
    stdout
  end

  # A snapshot frame of `count` processes with long command lines; `n`
  # changes one process's CPU time, so every frame is a new value.
  defp snapshot(count, n) do
    args = String.duplicate("a", 400)

    lines =
      for pid <- 10..(9 + count) do
        ticks = if pid == 10, do: 100 + n, else: 100

        "P #{pid} (p#{pid}) S 1 #{pid} #{pid} 0 -1 0 0 0 0 0 #{ticks} 50 0 0 20 0 1 0 500 1000 64 0" <>
          "\x1f/\x1f#{args}\x1f"
      end

    body =
      Enum.join(["H 100 4096 900", "S btime 1700000000"] ++ lines ++ ["N #{count}"], "\n") <> "\n"

    {:binary, "MACUS1 #{byte_size(body)}\n" <> body}
  end

  # Process 10's user ticks, the marker `snapshot/2` sets (its system ticks
  # are 50, at 100 ticks a second).
  defp ticks(%{"processes" => [%{"pid" => 10, "cpu_s" => cpu_s} | _]}),
    do: round(cpu_s * 100) - 50

  # Reads pushes until one is a snapshot of process 10 with `ticks`.
  defp await_snapshot(ws, topic, ticks, deadline) do
    {ws, frames} = take_frames(ws, deadline)

    found =
      Enum.any?(frames, fn
        {:text, text} ->
          case Jason.decode!(text) do
            [_, _, ^topic, "snapshot", %{"snapshot" => snapshot}] -> ticks(snapshot) == ticks
            _ -> false
          end

        _ ->
          false
      end)

    ws = %{ws | frames: []}
    if found, do: ws, else: await_snapshot(ws, topic, ticks, deadline)
  end

  defp take_frames(ws, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining <= 0, do: flunk("no snapshot before the deadline")

    case Mint.WebSocket.recv(ws.conn, 0, remaining) do
      {:ok, conn, responses} ->
        data = for {:data, ref, data} <- responses, ref == ws.ref, into: "", do: data
        {:ok, websocket, frames} = Mint.WebSocket.decode(ws.websocket, data)
        {%{ws | conn: conn, websocket: websocket}, ws.frames ++ frames}

      {:error, _conn, reason, _} ->
        flunk("live socket failed: #{inspect(reason)}")
    end
  end

  # -- relayed exchanges -----------------------------------------------------

  defp tls_opts(context), do: LiveClient.tls_opts(context.pin, context.incus)

  defp http!(context) do
    {:ok, conn} =
      Mint.HTTP.connect(:https, "127.0.0.1", context.port,
        protocols: [:http1],
        mode: :passive,
        transport_opts: tls_opts(context)
      )

    {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", "/1.0/instances", [], nil)
    {200, body} = collect(conn, ref, nil, "")
    assert Jason.decode!(body)["metadata"] == ["/1.0/instances/c1", "/1.0/instances/c2"]
  end

  defp collect(conn, ref, status, body) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 5_000)

    {status, body, done} =
      Enum.reduce(responses, {status, body, false}, fn
        {:status, ^ref, status}, {_, b, d} -> {status, b, d}
        {:data, ^ref, data}, {s, b, d} -> {s, b <> data, d}
        {:done, ^ref}, {s, b, _} -> {s, b, true}
        _, acc -> acc
      end)

    if done do
      Mint.HTTP.close(conn)
      {status, body}
    else
      collect(conn, ref, status, body)
    end
  end

  # An operation WebSocket through the gateway: its control frame, then a
  # 50 kB binary frame echoed.
  defp websocket!(context) do
    {:ok, conn} =
      Mint.HTTP.connect(:https, "127.0.0.1", context.port,
        protocols: [:http1],
        mode: :passive,
        transport_opts: tls_opts(context)
      )

    {:ok, conn, ref} =
      Mint.WebSocket.upgrade(:wss, conn, "/1.0/operations/op1/websocket?secret=s3", [])

    {:ok, conn, responses} = Mint.WebSocket.recv(conn, 0, 5_000)
    assert {:status, ref, 101} in responses
    headers = for {:headers, ^ref, headers} <- responses, header <- headers, do: header
    {:ok, conn, websocket} = Mint.WebSocket.new(conn, ref, 101, headers)
    data = for {:data, ^ref, data} <- responses, into: "", do: data
    ws = %{conn: conn, ref: ref, websocket: websocket, frames: []}
    {ws, [{:text, _control}]} = ws_frames(ws, data, 1)
    binary = :crypto.strong_rand_bytes(50_000)
    {:ok, websocket, encoded} = Mint.WebSocket.encode(ws.websocket, {:binary, binary})
    {:ok, conn} = Mint.WebSocket.stream_request_body(ws.conn, ref, encoded)
    {_ws, [{:binary, ^binary}]} = ws_frames(%{ws | conn: conn, websocket: websocket}, "", 1)
    Mint.HTTP.close(conn)
  end

  defp ws_frames(ws, data, count) do
    {:ok, websocket, frames} = Mint.WebSocket.decode(ws.websocket, data)
    ws = %{ws | websocket: websocket, frames: ws.frames ++ frames}

    if length(ws.frames) >= count do
      {taken, rest} = Enum.split(ws.frames, count)
      {%{ws | frames: rest}, taken}
    else
      {:ok, conn, responses} = Mint.WebSocket.recv(ws.conn, 0, 5_000)

      ws_frames(
        %{ws | conn: conn},
        for({:data, r, d} <- responses, r == ws.ref, into: "", do: d),
        count
      )
    end
  end

  # A raw SFTP upgrade through the gateway: the backend's initial bytes,
  # then 64 KiB tunnelled both ways.
  defp raw!(context) do
    {:ok, socket} =
      :ssl.connect(
        ~c"127.0.0.1",
        context.port,
        tls_opts(context) ++ [active: false, mode: :binary],
        5_000
      )

    :ok =
      :ssl.send(
        socket,
        "GET /1.0/instances/fixture/sftp HTTP/1.1\r\nhost: 127.0.0.1\r\n" <>
          "connection: Upgrade\r\nupgrade: sftp\r\n\r\n"
      )

    {head, rest} = read_head(socket, "")
    assert head =~ "HTTP/1.1 101 "
    assert receive_exact(socket, rest, byte_size(context.initial)) == context.initial
    payload = :binary.copy(<<0, 255, 2, 128>>, 16_384)
    :ok = :ssl.send(socket, payload)
    assert receive_exact(socket, "", byte_size(payload)) == payload
    :ssl.close(socket)
  end

  defp read_head(socket, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        {head, rest}

      [_] ->
        {:ok, data} = :ssl.recv(socket, 0, 5_000)
        read_head(socket, acc <> data)
    end
  end

  defp receive_exact(_socket, acc, size) when byte_size(acc) >= size,
    do: binary_part(acc, 0, size)

  defp receive_exact(socket, acc, size) do
    {:ok, data} = :ssl.recv(socket, 0, 5_000)
    receive_exact(socket, acc <> data, size)
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    fun.()
    System.monotonic_time(:millisecond) - started
  end

  # -- client events (task 2.7) ----------------------------------------------

  describe "client events" do
    test "every channel the socket routes to is covered here" do
      {:ok, modules} = :application.get_key(:macus, :modules)

      channels =
        for module <- modules,
            Code.ensure_loaded?(module),
            function_exported?(module, :__socket__, 1),
            # Fixtures of other servers are not routed here.
            not String.starts_with?(inspect(module), "Macus.TestSupport."),
            do: module

      assert Enum.sort(channels) == Enum.sort(Map.keys(@channels))

      for {module, topic} <- @channels do
        assert {channel, _opts} = MacusWeb.LiveSocket.__channel__(topic)
        assert channel == module
      end
    end

    test "are refused on every joined topic and dispatch nothing", context do
      # A certificate for the Incus topics, and for the others a credential with
      # the owner-local principal, which may also read at exOS.
      ws = live(context, identity: context.incus, token: exos!(context))

      ws =
        Enum.reduce(@channels, ws, fn {_module, topic}, ws ->
          {ws, "ok", %{"v" => 1}} = LiveClient.call(ws, topic, "phx_join", %{}, "j-" <> topic)
          ws
        end)

      open(context)
      stdout = stdout()
      send(stdout, {:frame, snapshot(2, 1)})

      ws =
        await_snapshot(
          ws,
          "instance:default:c1",
          101,
          System.monotonic_time(:millisecond) + 5_000
        )

      # The observers also reach the Incus fixture on their own, apart from
      # the snapshot awaited above: the runtime observer reads GET /1.0 and
      # GET /1.0/resources once access opens, and the instance observer
      # closes its exec's input when it starts the exec. That end travels on
      # the exec's stdin channel, in no order with the snapshot on its
      # stdout channel, and the fixture reports it once. Both are awaited
      # before the requests are read and the flush, so a late one is not
      # taken below for something a client event dispatched.
      wait_until(&runtime_read?/0)
      assert_receive {:exec_stdin, ""}, 5_000

      # The activity observer has read its snapshot and joined at exOS.
      wait_until(fn -> List.keymember?(ExOSChannels.Hub.log(), :join, 0) end)

      # Everything the observers asked for so far, and what runs now.
      requests = RuntimeEventsFixture.requests(context.daemon)
      exos = ExOSChannels.Hub.log()
      observers = Observers.count()
      assert observers == 4
      flush_incus()

      events = [
        "exec",
        "signal",
        "stop",
        "restart",
        "delete",
        "snapshot",
        "status",
        "upsert",
        "remove",
        "records",
        "unavailable",
        "heartbeat",
        "phx_reply",
        "phx_error",
        "phx_close",
        "access",
        ""
      ]

      payload = %{
        "pid" => 1,
        "signal" => 9,
        "command" => ["sh", "-c", "true"],
        "project" => "default",
        "name" => "c1",
        "state" => "stopped"
      }

      ws =
        for {_module, topic} <- @channels, event <- events, reduce: ws do
          ws ->
            {ws, "error", %{"reason" => "not_allowed"}} =
              LiveClient.call(ws, topic, event, payload, "j-" <> topic)

            ws
        end

      # A binary push reaches the channel as well, and is refused.
      ws =
        for {_module, topic} <- @channels, reduce: ws do
          ws ->
            {ws, "error", %{"reason" => "not_allowed"}} =
              LiveClient.call_binary(ws, topic, "exec", <<1, 2, 3>>, "j-" <> topic)

            ws
        end

      # The socket's own topic answers only the heartbeat, and a topic
      # that is not joined is not served, so neither starts anything.
      {ws, "ok", %{}} = LiveClient.call(ws, "phoenix", "heartbeat")

      for {topic, event} <- [
            {"phoenix", "exec"},
            {"instance:default:c2", "exec"},
            {"access:all", "records"},
            {"activity:other", "exec"}
          ],
          reduce: ws do
        ws ->
          {ws, "error", %{"reason" => "unmatched topic"}} =
            LiveClient.call(ws, topic, event, payload)

          ws
      end

      # Nothing was dispatched: no Incus request, no input to the exec, no
      # control message, no request to runtime.sock or exOS and no new observer.
      refute_receive {:incus, _, _, _, _}, 200
      refute_received {:exec_stdin, _}
      refute_received {:incus_control, _, _}
      assert RuntimeEventsFixture.requests(context.daemon) == requests
      assert ExOSChannels.Hub.log() == exos
      assert Observers.count() == observers

      # The topics still serve.
      send(stdout, {:frame, snapshot(2, 2)})

      ws =
        await_snapshot(
          ws,
          "instance:default:c1",
          102,
          System.monotonic_time(:millisecond) + 5_000
        )

      LiveClient.close(ws)
    end
  end

  # Agents use a fixture exOS. Returns the token of a caller that may join
  # every topic that takes one.
  defp exos!(context) do
    {:ok, state} = Macus.Configuration.new(context.state_dir)
    {:ok, key} = Macus.ExOS.Key.create(state, context.uid)
    names = [gateway: "macus", audience: "vz", target: "vz-1", domain: "macus.internal"]
    {:ok, client} = Macus.ExOS.Client.new(state, context.uid, [key: key] ++ names)
    Application.put_env(:macus, Macus.MCP.ExOS, client: {__MODULE__, :exos, [client]})

    seed = %{
      "version" => 1,
      "host_id" => "vz",
      "domain" => "macus.internal",
      "targets" => ["vz-1"],
      "gateways" => [%{"id" => "macus", "keys" => [Macus.ExOS.Key.seed_entry(key)]}]
    }

    start_supervised!({ExOSChannels.Hub, seed})
    endpoint = ExOSChannels.start(Macus.Configuration.exos_socket(state))

    on_exit(fn ->
      kill_observers()
      if Process.alive?(endpoint), do: Supervisor.stop(endpoint, :shutdown, 5_000)
    end)

    {token, record} =
      AuthFixtures.token!(["runtime.read", "incus.read"], principal: "macus-local-cli")

    AuthFixtures.store!(context.state_dir, [record])
    Macus.TestSupport.StoreFixtures.projects!(state, context.uid)

    {:ok, _} =
      Macus.Store.run(state, fn ->
        Macus.Store.WorkloadRoutes.change(context.uid, "exos")
      end)

    token
  end

  def exos(client), do: {:ok, client}

  # The runtime observer has finished the Incus read it starts when access
  # opens: its value no longer says it is reading.
  defp runtime_read? do
    case Observers.whereis(Macus.Live.Runtime, :runtime) do
      nil -> false
      pid -> match?({:value, %{"incus" => %{"state" => "open"}}}, :sys.get_state(pid).current)
    end
  end

  defp flush_incus do
    receive do
      {:incus, _, _, _, _} -> flush_incus()
      {:incus_request_body, _, _, _} -> flush_incus()
      {:exec_stdin, _} -> flush_incus()
      {:incus_control, _, _} -> flush_incus()
    after
      0 -> :ok
    end
  end

  # -- a stalled subscriber (task 2.8) ---------------------------------------

  for transport <- ["teals", "ssl"] do
    describe "a stalled subscriber on #{transport}" do
      @describetag transport: transport

      test "delays neither relayed HTTP, WebSocket and raw exchanges nor other subscribers",
           context do
        topic = "instance:default:c1"

        # Before any live load: how long the same exchanges take.
        baseline = timed(fn -> exchanges(context) end)

        stalled = live(context, identity: context.incus)
        {stalled, "ok", _} = LiveClient.call(stalled, topic, "phx_join", %{}, "j1")
        open(context)
        stdout = stdout()

        [{socket_pid, _}] =
          Enum.filter(Macus.Live.Sockets.entries(), fn {_pid, entry} ->
            entry.certificate.certificate == context.incus.der
          end)

        # A healthy subscriber of the same topic reads in its own process
        # and reports each snapshot it is pushed.
        test = self()
        healthy = spawn_link(fn -> healthy(context, topic, test) end)
        assert_receive {:healthy_joined, ^healthy}, 5_000

        # The stalled client reads nothing from here on. Snapshots of about
        # 600 kB each fill the TCP buffers until the server's socket process
        # is blocked writing to it, with pushes queued behind. Each is sent
        # once the healthy subscriber has the one before, so the other
        # subscriber is shown to get every snapshot, and the server never
        # holds a backlog of them, however slow the host: none of that work
        # is still running when the exchanges are timed below.
        deadline = System.monotonic_time(:millisecond) + 30_000
        n = pump_until_stalled(stdout, healthy, socket_pid, 1, deadline)

        # The stall is real, and the other subscriber is still pushed the
        # next snapshot promptly.
        assert stalled?(socket_pid)
        send(stdout, {:frame, snapshot(1_200, n + 1)})
        assert_receive {:healthy_snapshot, ^healthy, ticks} when ticks == 101 + n, 5_000
        assert stalled?(socket_pid)

        # While it lasts, relayed exchanges keep their responses and stay
        # within the bound they have without it.
        stalled_ms = timed(fn -> exchanges(context) end)

        assert stalled_ms < max(3 * baseline, 2_000),
               "#{stalled_ms} ms stalled, #{baseline} ms before"

        assert stalled?(socket_pid)

        # The stalled socket is still open; when its client goes, the server
        # releases it.
        assert Process.alive?(socket_pid)
        ref = Process.monitor(socket_pid)
        Mint.HTTP.close(stalled.conn)
        assert_receive {:DOWN, ^ref, :process, ^socket_pid, _}, 10_000
      end

      test "a stalled access subscriber is disconnected; exchanges, the log and other subscribers continue",
           context do
        start_supervised!(
          {Macus.Proxy.AccessLog, [state_dir: context.state_dir, uid: context.uid]}
        )

        baseline = timed(fn -> exchanges(context) end)

        stalled = live(context, token: context.local_token)
        {stalled, "ok", %{"records" => _}} = LiveClient.call(stalled, "access", "phx_join")
        [{socket_pid, %{certificate: nil}}] = Macus.Live.Sockets.entries()

        [channel] =
          for {channel, {_, ^socket_pid, _}} <- :sys.get_state(Macus.Live.AccessLog).subscribers,
              do: channel

        channel_ref = Process.monitor(channel)

        test = self()
        healthy = spawn_link(fn -> healthy_access(context, test) end)
        assert_receive {:healthy_joined, ^healthy}, 5_000

        # The stalled client reads nothing from here on. Load records of
        # 8 kB each, through the log's own handler, fill the TCP buffers
        # until its socket process is blocked writing with pushes queued
        # behind, and the server drops the subscriber.
        before = Macus.Proxy.AccessLog.stats()
        pumper = spawn_link(fn -> pump_records(test) end)
        assert_receive {:DOWN, ^channel_ref, :process, ^channel, {:shutdown, :overrun}}, 30_000

        # Its socket is still blocked; only the channel was closed.
        assert Process.alive?(socket_pid)
        assert {:message_queue_len, queued} = Process.info(socket_pid, :message_queue_len)
        assert queued > 0

        # While records keep coming, relayed exchanges keep their responses
        # and the bound they have without the load.
        first = marker(context, "/marker/before")
        stalled_ms = timed(fn -> exchanges(context) end)
        emit_record("/marker/after")

        assert stalled_ms < max(3 * baseline, 2_000),
               "#{stalled_ms} ms stalled, #{baseline} ms before"

        # Every exchange was written, and the other subscriber was pushed
        # each record up to the last.
        assert_receive {:healthy_marker, ^healthy, "/marker/after"}, 5_000
        send(pumper, :stop)
        assert_receive :pumped, 5_000
        assert Macus.Proxy.AccessLog.stats().dropped == before.dropped

        # A stream's record is written when it has ended, which may be after
        # the last marker.
        expected = %{
          {"http", "/1.0/instances", 200} => 3,
          {"websocket", "/1.0/operations/op1/websocket", 101} => 3,
          {"raw", "/1.0/instances/fixture/sftp", 101} => 3
        }

        wait_until(fn -> relayed_after(context, first) == expected end)

        ref = Process.monitor(socket_pid)
        Mint.HTTP.close(stalled.conn)
        assert_receive {:DOWN, ^ref, :process, ^socket_pid, _}, 10_000
      end
    end
  end

  # A record through the access log's handler, as the library emits one.
  defp emit_record(path) do
    :telemetry.execute(
      Macus.Proxy.AccessLog.event(),
      %{duration: 1_000, request_bytes: 0, response_bytes: 10},
      %{
        protocol: :http,
        method: "GET",
        path: path,
        peer_address: {127, 0, 0, 1},
        peer_port: 4_000,
        admitted_as: :caller,
        status: 200,
        outcome: :ok
      }
    )
  end

  # Emits a marker record and returns it as written.
  defp marker(context, path) do
    emit_record(path)
    Enum.find(logged(context), &(&1["path"] == path))
  end

  defp pump_records(test) do
    load = "/1.0/load/" <> String.duplicate("a", 8_000)
    for _ <- 1..20, do: emit_record(load)

    receive do
      :stop -> send(test, :pumped)
    after
      50 -> pump_records(test)
    end
  end

  defp access_file(state_dir),
    do: Path.join(Macus.Proxy.AccessLog.logs_dir(state_dir), Macus.Proxy.AccessLog.file_name())

  # Every record in the log and its archives.
  defp logged(context) do
    :ok = :logger_std_h.filesync(Macus.Proxy.AccessLog.handler_id())
    file = access_file(context.state_dir)

    for path <- [file | for(n <- 0..4, do: "#{file}.#{n}")],
        {:ok, text} <- [File.read(path)],
        line <- String.split(text, "\n", trim: true),
        do: Jason.decode!(line)
  end

  # The relayed exchanges written after `marker`, by protocol, path and
  # status.
  defp relayed_after(context, marker) do
    for record <- logged(context),
        seq(record) > seq(marker),
        record["protocol"] in ["http", "websocket", "raw"],
        not String.starts_with?(record["path"], ["/1.0/load/", "/marker/"]) do
      {record["protocol"], record["path"], record["status"]}
    end
    |> Enum.frequencies()
  end

  defp seq(%{"id" => id}), do: id |> String.split("-") |> List.last() |> String.to_integer()

  defp healthy_access(context, test) do
    ws = live(context, token: context.local_token)
    {ws, "ok", _} = LiveClient.call(ws, "access", "phx_join")
    send(test, {:healthy_joined, self()})
    healthy_access_loop(ws, test)
  end

  defp healthy_access_loop(ws, test) do
    {ws, frames} = take_frames(ws, System.monotonic_time(:millisecond) + 60_000)

    for {:text, text} <- frames,
        [_, _, "access", "records", %{"records" => records}] <- [Jason.decode!(text)],
        %{"path" => "/marker/" <> _ = path} <- records do
      send(test, {:healthy_marker, self(), path})
    end

    healthy_access_loop(%{ws | frames: []}, test)
  end

  # One of each relayed exchange, three times.
  defp exchanges(context) do
    for _ <- 1..3 do
      http!(context)
      websocket!(context)
      raw!(context)
    end
  end

  # Whether the socket process is blocked in its transport's send, with at
  # least four pushes queued behind it.
  defp stalled?(socket_pid) do
    {:current_stacktrace, stack} = Process.info(socket_pid, :current_stacktrace)
    {:message_queue_len, queued} = Process.info(socket_pid, :message_queue_len)

    queued >= 4 and match?([{:gen, :do_call, 4, _} | _], stack) and
      Enum.any?(stack, &match?({:cowboy_websocket, :handler_call, 6, _}, &1))
  end

  # Sends snapshot `n`, then each next one once the healthy subscriber has
  # the one before, until the stalled socket process is blocked writing
  # (`stalled?/1`); returns the number of the last one sent.
  defp pump_until_stalled(stdout, healthy, socket_pid, n, deadline) do
    send(stdout, {:frame, snapshot(1_200, n)})
    assert_receive {:healthy_snapshot, ^healthy, ticks} when ticks == 100 + n, 5_000

    cond do
      stalled?(socket_pid) -> n
      System.monotonic_time(:millisecond) > deadline -> flunk("the socket never stalled")
      true -> pump_until_stalled(stdout, healthy, socket_pid, n + 1, deadline)
    end
  end

  defp healthy(context, topic, test) do
    ws = live(context, identity: context.other)
    {ws, "ok", _} = LiveClient.call(ws, topic, "phx_join", %{}, "h1")
    send(test, {:healthy_joined, self()})
    healthy_loop(ws, topic, test)
  end

  defp healthy_loop(ws, topic, test) do
    {ws, frames} = take_frames(ws, System.monotonic_time(:millisecond) + 60_000)

    for {:text, text} <- frames,
        [_, _, ^topic, "snapshot", %{"snapshot" => snapshot}] <- [Jason.decode!(text)] do
      send(test, {:healthy_snapshot, self(), ticks(snapshot)})
    end

    healthy_loop(%{ws | frames: []}, topic, test)
  end
end
