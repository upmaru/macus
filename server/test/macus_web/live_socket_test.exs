defmodule MacusWeb.LiveSocketTest do
  # The /live socket behind Macus.Gateway's own TLS listener, on both
  # transports. The listener name, trust, bearer store, socket registry and
  # sweepers are global.
  use ExUnit.Case, async: false

  # Unmatched topics and killed sockets are logged.
  @moduletag capture_log: true

  alias Macus.Proxy.Trust
  alias Macus.TestSupport.{AuthFixtures, DexFixtures, IncusBackend, LiveClient, NativeBackend}
  alias Macus.TestSupport.TLSIdentity

  @revision String.duplicate("ab12", 10)

  setup context do
    # Sockets of the previous test close asynchronously once its client
    # connections are gone; every test starts with none open.
    wait_until(fn -> Macus.Live.Sockets.count() == 0 end)
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state_dir, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(state_dir, uid)
    {:ok, state} = Macus.Configuration.new(state_dir)
    certs = Path.join(root, "certs")
    File.mkdir!(certs)
    File.chmod!(certs, 0o700)

    build = Application.fetch_env(:macus, Macus.Build)
    proxy = Application.fetch_env(:macus, Macus.Proxy)
    Application.put_env(:macus, Macus.Build, revision: @revision)

    Application.put_env(:macus, Macus.Proxy,
      api_extensions: ["certificate_update", "instances", "instance_nbd"]
    )

    on_exit(fn ->
      restore(Macus.Build, build)
      restore(Macus.Proxy, proxy)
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
    docker = TLSIdentity.self_signed(certs, "docker")
    other = TLSIdentity.self_signed(certs, "other")
    guest = TLSIdentity.self_signed(certs, "guest", "incus-guest")
    trust!(state, %{"incus" => [incus, other], "docker" => [docker]})

    {token, record} = AuthFixtures.token!(["runtime.read"])
    AuthFixtures.store!(state_dir, [record])

    %{
      state: state,
      state_dir: state_dir,
      gateway: gateway,
      port: port,
      pin: gateway.certificate.der,
      sock: Path.join(state_dir, "incus.sock"),
      incus: incus,
      docker: docker,
      other: other,
      guest: guest,
      token: token,
      record: record
    }
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:macus, key, value)
  defp restore(key, :error), do: Application.delete_env(:macus, key)

  defp trust!(state, scopes) do
    now = DateTime.utc_now()

    for scope <- ["incus", "docker"] do
      entries =
        for %{der: der} <- Map.get(scopes, scope, []),
            do: Trust.entry(der, "fixture", "", now, scope)

      path = Trust.path(state, scope)
      tmp = path <> ".tmp"
      File.write!(tmp, Jason.encode!(%{"schema_version" => 1, "certificates" => entries}))
      File.chmod!(tmp, 0o600)
      File.rename!(tmp, path)
    end
  end

  defp live(context, opts), do: LiveClient.connect(context.port, context.pin, opts)

  # A Phoenix Channels exchange: the heartbeat is answered, and a topic that
  # does not exist is refused by the socket, not the gateway. The activity topic
  # does not exist either while agents use the direct route.
  defp assert_channels!(ws) do
    {ws, "ok", %{}} = LiveClient.call(ws, "phoenix", "heartbeat")
    {ws, "error", unmatched} = LiveClient.call(ws, "nothing", "phx_join")
    assert unmatched == %{"reason" => "unmatched topic"}
    {ws, "error", ^unmatched} = LiveClient.call(ws, "activity:vz-1", "phx_join")
    ws
  end

  defp request(context, path, identity, headers \\ []) do
    {:ok, conn} =
      Mint.HTTP.connect(:https, "127.0.0.1", context.port,
        protocols: [:http1],
        mode: :passive,
        transport_opts: LiveClient.tls_opts(context.pin, identity)
      )

    {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", path, headers, nil)
    collect(conn, ref, nil, "")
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

  # A native WebSocket through the same listener: one event from the fixture.
  defp native_events!(context) do
    {:ok, conn} =
      Mint.HTTP.connect(:https, "127.0.0.1", context.port,
        protocols: [:http1],
        mode: :passive,
        transport_opts: LiveClient.tls_opts(context.pin, context.incus)
      )

    {:ok, conn, ref} = Mint.WebSocket.upgrade(:wss, conn, "/1.0/events", [])
    {:ok, conn, responses} = Mint.WebSocket.recv(conn, 0, 5_000)
    assert {:status, ref, 101} in responses
    headers = for {:headers, ^ref, headers} <- responses, header <- headers, do: header
    {:ok, conn, websocket} = Mint.WebSocket.new(conn, ref, 101, headers)
    data = for {:data, ^ref, data} <- responses, into: "", do: data
    {:ok, _websocket, frames} = event_frames(conn, ref, websocket, data)
    assert [{:text, event} | _] = frames
    assert Jason.decode!(event)["type"]
    Mint.HTTP.close(conn)
  end

  defp event_frames(conn, ref, websocket, data) do
    {:ok, websocket, frames} = Mint.WebSocket.decode(websocket, data)

    if frames == [] do
      {:ok, conn, responses} = Mint.WebSocket.recv(conn, 0, 5_000)
      event_frames(conn, ref, websocket, for({:data, ^ref, d} <- responses, into: "", do: d))
    else
      {:ok, websocket, frames}
    end
  end

  # A native raw upgrade through the same listener, tunnelling bytes.
  defp native_raw!(context) do
    initial = <<0, 255, 128, 13, 10>>

    start_supervised!(
      {NativeBackend, %{path: context.sock, protocol: "sftp", observer: self(), initial: initial}}
    )

    {:ok, socket} =
      :ssl.connect(
        ~c"127.0.0.1",
        context.port,
        LiveClient.tls_opts(context.pin, context.incus) ++ [active: false, mode: :binary],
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
    assert receive_exact(socket, rest, byte_size(initial)) == initial
    :ok = :ssl.send(socket, "ping")
    assert receive_exact(socket, "", 4) == "ping"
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

  for transport <- ["teals", "ssl"] do
    describe "on #{transport}" do
      @describetag transport: transport

      test "a Phoenix Channels upgrade completes behind the gateway handler chain", context do
        refute Macus.Docker.docker_path?("/live/websocket")
        refute Macus.Docker.docker_path?("/live")

        # Admitted on the certificate alone, so the TLS peer certificate
        # reached `peer_data` through this transport.
        assert {:ok, ws} = live(context, identity: context.incus)
        ws = assert_channels!(ws)

        [{pid, %{id: id, certificate: certificate}}] = Macus.Live.Sockets.entries()
        assert certificate.certificate == context.incus.der
        assert certificate.fingerprint == Trust.fingerprint(context.incus.der)

        # Each socket has its own id, and Phoenix's "disconnect" broadcast to
        # it closes that socket alone, normally.
        assert {:ok, other} = live(context, identity: context.incus)
        other = assert_channels!(other)
        ids = for {_pid, %{id: id}} <- Macus.Live.Sockets.entries(), do: id
        assert [_, _] = Enum.uniq(ids)
        assert Enum.all?(ids, &String.starts_with?(&1, "live_socket:"))
        ref = Process.monitor(pid)
        assert :ok = MacusWeb.LiveSocket.disconnect(id)
        assert {:closed, 1000} = LiveClient.await_close(ws, 5_000)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
        assert LiveClient.await_close(other, 200) == :open
        LiveClient.close(other)
        wait_until(fn -> Macus.Live.Sockets.count() == 0 end)
        assert {:ok, ws} = live(context, identity: context.incus)
        ws = assert_channels!(ws)

        # Native routes and WebSockets on the same listener are unaffected.
        IncusBackend.start!(context.sock, self(), context.guest.pem)
        assert {200, _} = request(context, "/1.0/certificates", context.incus)
        native_events!(context)
        assert {403, _} = request(context, "/1.0/certificates", nil)

        # Docker routes keep their own answer: refused without a Docker
        # certificate on teals, unknown on ssl.
        {status, body} = request(context, "/_ping", nil)

        if context.transport == "teals" do
          assert status == 403
          assert body =~ "docker scope"
        else
          assert status == 404
        end

        # The live socket is still serving.
        _ws = assert_channels!(ws)
      end

      test "native raw upgrades are unaffected", context do
        assert {:ok, ws} = live(context, identity: context.incus)
        native_raw!(context)
        _ws = assert_channels!(ws)
      end
    end
  end

  describe "connect" do
    test "admits a bearer credential, an incus certificate or both", context do
      assert {:ok, ws} = live(context, token: context.token)
      assert_channels!(ws)
      assert {:ok, ws} = live(context, identity: context.incus)
      assert_channels!(ws)
      assert {:ok, ws} = live(context, identity: context.incus, token: context.token)
      assert_channels!(ws)
    end

    test "refuses no credential, a docker-only certificate and an untrusted one", context do
      untrusted = TLSIdentity.self_signed(Path.dirname(context.incus.certfile), "untrusted")

      assert {:error, 403} = live(context, [])
      assert {:error, 403} = live(context, identity: context.docker)
      assert {:error, 403} = live(context, identity: untrusted)
      assert Macus.Live.Sockets.count() == 0

      # A docker certificate adds nothing, and takes nothing away.
      assert {:ok, ws} = live(context, identity: context.docker, token: context.token)
      assert_channels!(ws)
      assert [{_pid, %{certificate: nil}}] = Macus.Live.Sockets.entries()
    end

    test "never takes a credential from the URL", context do
      assert {:error, 403} = live(context, query: "vsn=2.0.0&token=" <> context.token)

      assert {:error, 403} =
               live(context, identity: context.incus, query: "vsn=2.0.0&token=" <> context.token)

      assert {:error, 403} = live(context, identity: context.incus, query: "vsn=2.0.0&x=1")
    end

    test "refuses a bearer token that does not verify, even with a certificate", context do
      {revoked, record} = AuthFixtures.token!(["runtime.read"])
      record = Map.put(record, "revoked_at", DateTime.to_iso8601(DateTime.utc_now()))
      AuthFixtures.store!(context.state_dir, [context.record, record])

      for token <- [revoked, "mcs_0000000000000000_nope", "not a token"] do
        assert {:error, 403} = live(context, identity: context.incus, token: token)
      end
    end

    test "refuses a browser origin", context do
      assert {:error, 403} =
               live(context,
                 identity: context.incus,
                 headers: [{"origin", "https://example.com"}]
               )
    end

    test "bounds the number of sockets", context do
      live = Application.get_env(:macus, Macus.Live)
      on_exit(fn -> Application.put_env(:macus, Macus.Live, live) end)
      Application.put_env(:macus, Macus.Live, Keyword.put(live, :max_sockets, 2))

      # Each socket holds its slot once its heartbeat is answered.
      {:ok, first} = live(context, token: context.token)
      first = assert_channels!(first)
      {:ok, second} = live(context, identity: context.incus)
      assert_channels!(second)
      # A full socket is a temporary 503, which the app's client retries;
      # a caller without credentials is still refused with 403 and learns
      # nothing about the slots.
      assert {:error, 503} = live(context, identity: context.incus, token: context.token)
      assert {:error, 503} = live(context, token: context.token)
      assert {:error, 403} = live(context, [])
      assert {:error, 403} = live(context, identity: context.docker)

      LiveClient.close(first)
      wait_until(fn -> Macus.Live.Sockets.count() == 1 end)
      {:ok, third} = live(context, token: context.token)
      # The upgrade is answered before the socket process claims its slot.
      assert_channels!(third)

      # The bound holds in the socket process too, however the race is lost.
      assert Macus.Live.Sockets.claim("live_socket:test", nil) == :error
    end

    test "simultaneous claims never exceed the bound" do
      live = Application.get_env(:macus, Macus.Live)
      on_exit(fn -> Application.put_env(:macus, Macus.Live, live) end)
      Application.put_env(:macus, Macus.Live, Keyword.put(live, :max_sockets, 4))
      assert Macus.Live.Sockets.count() == 0

      # Every claimant waits for one signal, claims, reports and stays alive
      # holding what it claimed until the test ends.
      test = self()

      claimants =
        for _ <- 1..24 do
          spawn_link(fn ->
            receive do: (:go ->
                           send(
                             test,
                             {:claimed, self(), Macus.Live.Sockets.claim("live_socket:test", nil)}
                           ))

            receive do: (:stop -> :ok)
          end)
        end

      Enum.each(claimants, &send(&1, :go))
      results = for pid <- claimants, do: receive(do: ({:claimed, ^pid, result} -> result))

      assert Enum.count(results, &(&1 == :ok)) == 4
      assert Enum.count(results, &(&1 == :error)) == 20
      assert Macus.Live.Sockets.count() == 4
      Enum.each(claimants, &send(&1, :stop))
    end
  end

  describe "runtime topic" do
    test "a runtime.read bearer joins through the listener; a certificate alone is refused",
         context do
      on_exit(fn ->
        if pid = Macus.Live.Observers.whereis(Macus.Live.Runtime, :runtime),
          do: Process.exit(pid, :kill)
      end)

      {:ok, bearer} = live(context, token: context.token)
      # No runtime.sock here: the join succeeds and says why nothing is current.
      {bearer, "ok", %{"v" => 1, "unavailable" => "runtime_unavailable"}} =
        LiveClient.call(bearer, "runtime", "phx_join")

      {:ok, certificate} = live(context, identity: context.incus)

      {_certificate, "error", %{"reason" => "unauthorized"}} =
        LiveClient.call(certificate, "runtime", "phx_join")

      LiveClient.close(bearer)
      LiveClient.close(certificate)
    end
  end

  describe "instances topic" do
    test "an incus certificate joins through the listener; a bearer alone or with a docker certificate is refused",
         context do
      on_exit(fn ->
        for {source, key} <- [{Macus.Live.Instances, :instances}, {Macus.Live.Runtime, :runtime}],
            pid = Macus.Live.Observers.whereis(source, key),
            do: Process.exit(pid, :kill)
      end)

      {:ok, bearer} = live(context, token: context.token)
      {:ok, docker} = live(context, identity: context.docker, token: context.token)

      for ws <- [bearer, docker] do
        {_ws, "error", %{"reason" => "unauthorized"}} =
          LiveClient.call(ws, "instances", "phx_join")
      end

      # Refused before anything is observed: no Incus request can follow.
      assert Macus.Live.Observers.whereis(Macus.Live.Instances, :instances) == nil
      assert Macus.Live.Observers.whereis(Macus.Live.Runtime, :runtime) == nil

      {:ok, certificate} = live(context, identity: context.incus)

      # No runtime.sock here, so Incus access is not open.
      {certificate, "ok", %{"v" => 1, "unavailable" => "incus_closed"}} =
        LiveClient.call(certificate, "instances", "phx_join")

      Enum.each([bearer, docker, certificate], &LiveClient.close/1)
    end
  end

  describe "instance topic" do
    test "an incus certificate joins through the listener; a bearer alone or with a docker certificate starts no exec",
         context do
      sources = [
        {Macus.Live.Instance, {"default", "c1"}},
        {Macus.Live.Instances, :instances},
        {Macus.Live.Runtime, :runtime}
      ]

      on_exit(fn ->
        for {source, key} <- sources,
            pid = Macus.Live.Observers.whereis(source, key),
            do: Process.exit(pid, :kill)
      end)

      {:ok, bearer} = live(context, token: context.token)
      {:ok, docker} = live(context, identity: context.docker, token: context.token)

      for ws <- [bearer, docker] do
        {_ws, "error", %{"reason" => "unauthorized"}} =
          LiveClient.call(ws, "instance:default:c1", "phx_join")
      end

      # Refused before anything is observed, so no exec can follow.
      for {source, key} <- sources, do: assert(Macus.Live.Observers.whereis(source, key) == nil)

      {:ok, certificate} = live(context, identity: context.incus)

      {certificate, "error", %{"reason" => "invalid_topic"}} =
        LiveClient.call(certificate, "instance:default:a/b", "phx_join")

      # No runtime.sock here, so Incus access is not open.
      {certificate, "ok", %{"v" => 1, "unavailable" => "incus_closed"}} =
        LiveClient.call(certificate, "instance:default:c1", "phx_join")

      Enum.each([bearer, docker, certificate], &LiveClient.close/1)
    end
  end

  describe "access topic" do
    test "only the owner-local credential joins through the listener; certificates of either scope and other bearers are refused",
         context do
      {local, record} =
        AuthFixtures.token!(["runtime.read", "runtime.write", "runtime.delete"],
          principal: "macus-local-cli"
        )

      {admin, admin_record} = AuthFixtures.token!(~w(runtime.read incus.native.admin))
      AuthFixtures.store!(context.state_dir, [context.record, record, admin_record])

      refused =
        for opts <- [
              [identity: context.incus],
              [identity: context.incus, token: context.token],
              [identity: context.docker, token: context.token],
              [token: admin]
            ] do
          {:ok, ws} = live(context, opts)
          {ws, "error", %{"reason" => "unauthorized"}} = LiveClient.call(ws, "access", "phx_join")
          ws
        end

      # The owner-local credential joins, alone or beside a certificate.
      joined =
        for opts <- [[token: local], [identity: context.incus, token: local]] do
          {:ok, ws} = live(context, opts)

          {ws, "ok", %{"v" => 1, "records" => records}} =
            LiveClient.call(ws, "access", "phx_join")

          assert is_list(records)
          ws
        end

      Enum.each(refused ++ joined, &LiveClient.close/1)
    end
  end

  describe "revocation" do
    test "a revoked bearer credential closes its socket and leaves others open", context do
      {:ok, bearer} = live(context, token: context.token)
      {:ok, certificate} = live(context, identity: context.incus)

      record = Map.put(context.record, "revoked_at", DateTime.to_iso8601(DateTime.utc_now()))
      AuthFixtures.store!(context.state_dir, [record])
      assert [_pid] = Macus.Auth.Streams.Watcher.check()

      # Phoenix's "disconnect" broadcast: a normal close, not a dropped
      # connection.
      assert {:closed, 1000} = LiveClient.await_close(bearer, 5_000)
      assert LiveClient.await_close(certificate, 200) == :open
      assert_channels!(certificate)
    end

    test "a socket admitted with both credentials closes when either is revoked", context do
      # The bearer credential is revoked; the certificate is still trusted.
      {:ok, both} = live(context, identity: context.incus, token: context.token)
      {:ok, certificate} = live(context, identity: context.incus)
      revoked = Map.put(context.record, "revoked_at", DateTime.to_iso8601(DateTime.utc_now()))
      AuthFixtures.store!(context.state_dir, [revoked])
      assert [_pid] = Macus.Auth.Streams.Watcher.check()
      assert {:closed, 1000} = LiveClient.await_close(both, 5_000)
      assert LiveClient.await_close(certificate, 200) == :open
      LiveClient.close(certificate)
      # Both first-phase sockets hold the same certificate, so the sweep below
      # would count either one still holding its slot.
      wait_until(fn -> Macus.Live.Sockets.count() == 0 end)

      # The certificate is removed; a bearer credential is still valid. A
      # revoked token never becomes active again, so this uses a new one.
      {token, record} =
        AuthFixtures.token!(context.record["scopes"], principal: context.record["principal"])

      AuthFixtures.store!(context.state_dir, [context.record, record])
      {:ok, both} = live(context, identity: context.incus, token: token)
      {:ok, bearer} = live(context, token: token)
      trust!(context.state, %{"incus" => [context.other], "docker" => [context.docker]})
      assert [_pid] = Macus.Live.Revocation.sweep(sweeper(context, []))
      assert {:closed, 1000} = LiveClient.await_close(both, 5_000)
      assert LiveClient.await_close(bearer, 200) == :open
      assert_channels!(bearer)
    end

    test "a certificate trust no longer grants incus closes its socket", context do
      for {change, expected} <- [
            removed: [],
            rescoped: [],
            expired: nil,
            unsafe: nil,
            unreadable: nil
          ] do
        trust!(context.state, %{
          "incus" => [context.incus, context.other],
          "docker" => [context.docker]
        })

        {:ok, revoked} = live(context, identity: context.incus)
        {:ok, kept} = live(context, identity: context.other)
        {:ok, bearer} = live(context, token: context.token)

        sweeper = revoke!(context, change)
        swept = Macus.Live.Revocation.sweep(sweeper)

        assert {:closed, 1000} = LiveClient.await_close(revoked, 5_000), "#{change}"
        assert LiveClient.await_close(bearer, 100) == :open, "#{change}"

        if expected == [] do
          # Only the changed certificate's socket closes.
          assert length(swept) == 1
          assert LiveClient.await_close(kept, 100) == :open, "#{change}"
          assert_channels!(kept)
        else
          # Every certificate socket closes: nothing in the store is trusted now.
          assert length(swept) == 2
          assert {:closed, 1000} = LiveClient.await_close(kept, 5_000), "#{change}"
        end

        assert_channels!(bearer)
        for ws <- [kept, bearer], do: LiveClient.close(ws)
        stop_supervised!(Macus.Live.Revocation)
        wait_until(fn -> Macus.Live.Sockets.count() == 0 end)
      end
    end

    test "the running sweeper closes a removed certificate's socket within 5 s", context do
      start_supervised!({Macus.Live.Revocation, name: :live_sweeper, interval: 1_000})
      {:ok, revoked} = live(context, identity: context.incus)
      {:ok, kept} = live(context, identity: context.other)

      trust!(context.state, %{"incus" => [context.other], "docker" => [context.docker]})
      removed_at = System.monotonic_time(:millisecond)
      assert {:closed, 1000} = LiveClient.await_close(revoked, 5_000)
      elapsed = System.monotonic_time(:millisecond) - removed_at
      assert elapsed < 5_000, "closed after #{elapsed} ms"
      assert LiveClient.await_close(kept, 1_200) == :open
    end

    test "a socket that does not close is killed after the grace period", context do
      # The 101 comes before the socket process claims its slot; a heartbeat
      # answered means it has.
      {:ok, ws} = live(context, identity: context.incus)
      assert_channels!(ws)
      [{pid, _}] = Macus.Live.Sockets.entries()
      :erlang.suspend_process(pid)

      sweeper =
        start_supervised!(
          {Macus.Live.Revocation,
           name: :live_sweeper, interval: :manual, grace: 50, store: fn -> :error end}
        )

      ref = Process.monitor(pid)
      assert [^pid] = Macus.Live.Revocation.sweep(sweeper)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
    end
  end

  describe "recorded frames" do
    @frames Path.expand(
              "../../../App/Tests/MacusAppCoreTests/Fixtures/live-frames.json",
              __DIR__
            )

    # MacusAppCore's channel client replays these frames in its tests
    # (add-native-app task 4.2). This test checks them against the socket on
    # every run, so the recording cannot drift from what Phoenix sends;
    # MACUS_RECORD_LIVE_FRAMES=1 writes them again.
    test "the frames the app's channel client replays are the frames the socket sends",
         context do
      on_exit(fn ->
        if pid = Macus.Live.Observers.whereis(Macus.Live.Runtime, :runtime),
          do: Process.exit(pid, :kill)
      end)

      script = [
        {:send, ~s([null,"1","phoenix","heartbeat",{}]), 1},
        # No runtime.sock here: the runtime topic joins as unavailable.
        {:send, ~s(["2","2","runtime","phx_join",{}]), 1},
        {:send, ~s(["3","3","instances","phx_join",{}]), 1},
        {:send, ~s(["4","4","nothing","phx_join",{}]), 1},
        # Pushes: the observer exits, and its replacement is unavailable.
        {:server, "observer_exited", 2},
        # The channel process fails: phx_error, and the client rejoins.
        {:server, "channel_crashed", 1},
        {:send, ~s(["5","5","runtime","phx_join",{}]), 1},
        {:send, ~s(["5","6","runtime","phx_leave",{}]), 2}
      ]

      {:ok, ws} = live(context, token: context.token)

      {ws, steps} =
        Enum.reduce(script, {ws, []}, fn
          {:send, text, count}, {ws, steps} ->
            ws = LiveClient.send_text(ws, text)
            {ws, received} = LiveClient.receive_texts(ws, count)
            {ws, steps ++ [%{"send" => text, "receive" => received}]}

          {:server, action, count}, {ws, steps} ->
            server_action!(action)
            {ws, received} = LiveClient.receive_texts(ws, count)
            {ws, steps ++ [%{"server" => action, "receive" => received}]}
        end)

      LiveClient.close(ws)

      recording = %{
        "about" =>
          "Phoenix Channels V2 frames on /live/websocket for a bearer credential with " <>
            "runtime.read, recorded by MacusWeb.LiveSocketTest. Do not edit by hand: run " <>
            "that test with MACUS_RECORD_LIVE_FRAMES=1.",
        "steps" => steps
      }

      if System.get_env("MACUS_RECORD_LIVE_FRAMES") == "1",
        do: File.write!(@frames, Jason.encode!(recording, pretty: true) <> "\n")

      assert Jason.decode!(File.read!(@frames)) == recording
    end
  end

  defp server_action!("observer_exited") do
    observer = Macus.Live.Observers.whereis(Macus.Live.Runtime, :runtime)
    Process.exit(observer, :kill)
  end

  defp server_action!("channel_crashed") do
    wait_until(fn ->
      case Macus.Live.Observers.whereis(Macus.Live.Runtime, :runtime) do
        nil -> false
        observer -> map_size(:sys.get_state(observer).subscribers) == 1
      end
    end)

    observer = Macus.Live.Observers.whereis(Macus.Live.Runtime, :runtime)
    [channel] = Map.keys(:sys.get_state(observer).subscribers)
    Process.exit(channel, :kill)
  end

  # Starts a manual sweeper that sees the certificate `context.incus` (and,
  # for a store-wide change, every certificate) without the incus scope.
  defp revoke!(context, :removed) do
    trust!(context.state, %{"incus" => [context.other], "docker" => [context.docker]})
    sweeper(context, [])
  end

  defp revoke!(context, :rescoped) do
    trust!(context.state, %{
      "incus" => [context.other],
      "docker" => [context.docker, context.incus]
    })

    sweeper(context, [])
  end

  defp revoke!(context, :expired),
    do: sweeper(context, clock: fn -> DateTime.add(DateTime.utc_now(), 3 * 86_400) end)

  defp revoke!(context, :unsafe) do
    File.chmod!(Trust.path(context.state, "incus"), 0o644)
    on_exit(fn -> File.chmod(Trust.path(context.state, "incus"), 0o600) end)
    sweeper(context, [])
  end

  defp revoke!(context, :unreadable) do
    File.write!(Trust.path(context.state, "incus"), "{")
    sweeper(context, [])
  end

  defp sweeper(_context, opts) do
    start_supervised!(
      {Macus.Live.Revocation, Keyword.merge([name: :live_sweeper, interval: :manual], opts)}
    )
  end

  defp wait_until(check, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 2_000

    cond do
      check.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met")

      true ->
        Process.sleep(20)
        wait_until(check, deadline)
    end
  end
end
