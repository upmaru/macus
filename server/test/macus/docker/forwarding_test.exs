defmodule Macus.Docker.ForwardingTest do
  use ExUnit.Case, async: true

  alias Macus.Docker.EngineCatalog
  alias Macus.Docker.Forwarding
  alias Macus.Docker.Forwarding.Inventory
  alias Macus.Docker.Forwarding.Source, as: ProductionSource
  alias Macus.TestSupport.{FakeEngine, IncusBackend}

  @first String.duplicate("a", 64)
  @second String.duplicate("b", 64)
  @loopback {127, 0, 0, 1}

  defmodule Source do
    alias Macus.Docker.Forwarding.Relay
    alias Opsmaru.Containers.Transport.Stream

    def policy(control), do: Agent.get(control, & &1.policy)

    def context(control),
      do: {:ok, %{identity: Agent.get(control, & &1.identity), control: control}}

    def snapshot(control, identity) do
      state = Agent.get(control, & &1)
      send(state.test, {:snapshot, identity, self()})

      if state.hold do
        receive do
          :release -> :ok
        end
      end

      state.inventory
    end

    def events(context, notify) do
      test = Agent.get(context.control, & &1.test)
      send(test, {:subscription, context.identity, self()})
      event_loop(notify)
    end

    defp event_loop(notify) do
      receive do
        :ready -> notify.({:ready, nil})
        :change -> notify.(:changed)
        :drop -> exit(:normal)
      end

      event_loop(notify)
    end

    def dial(context, %{port: port, container_id: id}, _deadline) do
      %{test: test, upstream: upstream} = Agent.get(context.control, & &1)
      send(test, {:dial, context.identity, port, id})

      with {:ok, socket} <-
             :gen_tcp.connect(
               {127, 0, 0, 1},
               upstream,
               [
                 :binary,
                 active: false,
                 exit_on_close: false,
                 buffer: 16_384
               ],
               1_000
             ) do
        {:ok, %Stream{adapter: Relay, handle: socket}}
      end
    end
  end

  defmodule NativeSource do
    def snapshot(control) do
      case Agent.get(control, &Map.get(&1, :native_inventory)) do
        {:ok, inventory} -> {:ok, %{identity: :native, control: control}, inventory}
        _ -> {:error, :native_inventory_unavailable}
      end
    end

    defdelegate dial(context, claim, deadline), to: Source
  end

  test "a confirmed native listener and established relay survive loss of the nested source" do
    nested_port = unused_port()
    native_port = unused_port()

    {server, control, events} =
      start_forwarding(nested_port, interval: 60_000, native_source: NativeSource)

    upstream = attach_upstream(control)
    Agent.update(control, &Map.put(&1, :native_inventory, native_claims(native_port)))
    Forwarding.native_changed(server)
    send(events, :ready)

    assert eventually(fn ->
             Enum.all?(
               [native_port, nested_port],
               &({&1, "listening", nil} in listener_reasons(server))
             )
           end)

    {:ok, client} = connect(native_port)
    assert_receive {:dial, :native, ^native_port, @second}, 1_000
    {:ok, backend} = :gen_tcp.accept(upstream, 1_000)
    send(events, :drop)
    await_status(server, native_port, "listening")
    assert {:error, :econnrefused} = connect(nested_port)
    assert :ok = :gen_tcp.send(client, "still native")
    assert {:ok, "still native"} = :gen_tcp.recv(backend, 12, 1_000)

    Agent.update(
      control,
      &Map.put(&1, :native_inventory, {:error, :native_inventory_unavailable})
    )

    Forwarding.native_changed(server)
    assert eventually(fn -> listener_reasons(server) == [] end)
    assert {:error, :closed} = :gen_tcp.recv(client, 0, 1_000)
  end

  test "a native and a nested claim for one Mac port share one conflict" do
    port = unused_port()

    {server, control, events} =
      start_forwarding(port, interval: 60_000, native_source: NativeSource)

    send(events, :ready)
    await_status(server, port, "listening")

    Agent.update(control, &Map.put(&1, :native_inventory, native_claims(port)))
    Forwarding.native_changed(server)
    await_status(server, port, "conflict", "ambiguous_claim")
    assert {:error, :econnrefused} = connect(port)

    Agent.update(control, &Map.put(&1, :native_inventory, {:ok, %{ports: %{}, unsupported: []}}))
    Forwarding.native_changed(server)
    await_status(server, port, "listening")
  end

  test "parses allocated and duplicate claims and reports unsupported bindings" do
    raw = [
      container(@first, [
        binding(55432, 5432),
        binding(49157, 80, ""),
        binding(49158, 443, "0.0.0.0"),
        binding(5599, 53, "0.0.0.0", "udp"),
        binding(49157, 80, "::"),
        binding(49158, 443, "192.0.2.19"),
        %{"PrivatePort" => 22, "Type" => "tcp"}
      ]),
      container(@second, [binding(49157, 81, "0.0.0.0")]),
      Map.put(container(@second, [binding(55431, 5432)]), "State", "exited")
    ]

    assert {:ok, inventory} = Inventory.parse(raw)
    assert [49157, 49158, 55432] == Enum.sort(Map.keys(inventory.ports))
    assert [first, second] = Enum.sort_by(inventory.ports[49157], & &1.container_id)
    assert {first.container_id, second.container_id} == {@first, @second}

    assert Enum.map(inventory.unsupported, &{&1.engine_address, &1.protocol}) ==
             [{"0.0.0.0", "udp"}, {"::", "tcp"}, {"192.0.2.19", "tcp"}]

    assert {:error, :invalid_inventory} =
             Inventory.parse([container(@first, [binding("55432", 5432)])])
  end

  test "subscribes before snapshot, retries an incumbent wildcard, and revokes on disable" do
    incumbent = listen({0, 0, 0, 0})
    port = port(incumbent)
    {server, control, events} = start_forwarding(port)

    refute_receive {:snapshot, _, _}, 80
    send(events, :ready)
    assert_receive {:snapshot, :original, _}, 500
    await_status(server, port, "conflict", "port_in_use")

    {:ok, incumbent_client} = connect(port)
    assert {:ok, accepted} = :gen_tcp.accept(incumbent, 500)
    assert :ok = :gen_tcp.shutdown(incumbent_client, :write)
    assert {:error, :closed} = :gen_tcp.recv(accepted, 0, 500)
    assert :ok = :gen_tcp.shutdown(accepted, :write)
    assert {:error, :closed} = :gen_tcp.recv(incumbent_client, 0, 500)
    :gen_tcp.close(incumbent_client)
    :gen_tcp.close(accepted)
    :gen_tcp.close(incumbent)
    await_status(server, port, "listening")

    attach_upstream(control)
    assert {:ok, client} = connect(port)
    assert_receive {:dial, :original, ^port, @first}, 500

    Agent.update(control, &%{&1 | policy: :disabled})
    assert :ok = Forwarding.invalidate(server)
    assert %{state: "disabled", listeners: []} = Forwarding.status(server)
    assert {:error, :closed} = :gen_tcp.recv(client, 0, 1_000)
    assert {:error, :econnrefused} = connect(port)
  end

  test "relays binary bytes and independently propagates each half-close" do
    port = unused_port()
    {server, control, events} = start_forwarding(port)
    upstream = attach_upstream(control)
    send(events, :ready)
    await_status(server, port, "listening")

    {:ok, client} = connect(port)
    {:ok, backend} = :gen_tcp.accept(upstream, 1_000)
    assert :ok = :gen_tcp.send(client, <<0, 255, 128>>)
    assert :ok = :gen_tcp.shutdown(client, :write)
    assert {:ok, <<0, 255, 128>>} = :gen_tcp.recv(backend, 3, 1_000)
    assert {:error, :closed} = :gen_tcp.recv(backend, 0, 1_000)
    assert :ok = :gen_tcp.send(backend, <<255, 0>>)
    assert :ok = :gen_tcp.shutdown(backend, :write)
    assert {:ok, <<255, 0>>} = :gen_tcp.recv(client, 2, 1_000)
    assert {:error, :closed} = :gen_tcp.recv(client, 0, 1_000)

    {:ok, client} = connect(port)
    {:ok, backend} = :gen_tcp.accept(upstream, 1_000)
    assert :ok = :gen_tcp.shutdown(backend, :write)
    assert {:error, :closed} = :gen_tcp.recv(client, 0, 1_000)
    assert :ok = :gen_tcp.send(client, "still writing")
    assert {:ok, "still writing"} = :gen_tcp.recv(backend, 13, 1_000)
    assert :ok = :gen_tcp.shutdown(client, :write)
    assert {:error, :closed} = :gen_tcp.recv(backend, 0, 1_000)
  end

  test "revokes old sessions and fences a refresh when a subscription drops" do
    port = unused_port()
    {server, control, events} = start_forwarding(port)
    upstream = attach_upstream(control)
    send(events, :ready)
    await_status(server, port, "listening")
    assert_receive {:snapshot, :original, _}, 500
    {:ok, client} = connect(port)
    {:ok, backend} = :gen_tcp.accept(upstream, 1_000)
    assert :ok = :gen_tcp.send(client, "old")
    assert {:ok, "old"} = :gen_tcp.recv(backend, 3, 1_000)

    Agent.update(control, &%{&1 | hold: true})
    send(events, :change)
    assert_receive {:snapshot, :original, refresh}, 1_000
    monitor = Process.monitor(refresh)

    Agent.update(
      control,
      &%{&1 | identity: :replacement, hold: false, inventory: claims(port, @second)}
    )

    send(events, :drop)

    assert_receive {:DOWN, ^monitor, :process, _, _}, 1_000
    assert {:error, :closed} = :gen_tcp.recv(client, 0, 1_000)
    assert {:error, :econnrefused} = connect(port)
    assert_receive {:subscription, :replacement, replacement}, 1_000
    send(replacement, :ready)
    await_status(server, port, "listening")
    assert {:ok, _} = connect(port)
    assert_receive {:dial, :replacement, ^port, @second}, 1_000
  end

  test "scheduled replacement retains a session until the new source loses verified inventory" do
    port = unused_port()
    {server, control, events} = start_forwarding(port, interval: 60_000)
    upstream = attach_upstream(control)
    send(events, :ready)
    assert_receive {:snapshot, :original, _}, 500
    await_status(server, port, "listening")

    assert {:ok, client} = connect(port)
    assert {:ok, backend} = :gen_tcp.accept(upstream, 1_000)
    assert :ok = :gen_tcp.send(client, "before")
    assert {:ok, "before"} = :gen_tcp.recv(backend, 6, 1_000)

    Agent.update(control, &%{&1 | hold: true})
    send(events, :change)
    assert_receive {:snapshot, :original, previous}, 1_000
    monitor = Process.monitor(events)

    send(server, {:event_renew, events})
    assert_receive {:subscription, :original, replacement}, 1_000
    send(replacement, :ready)
    assert :ok = :gen_tcp.send(backend, "during")
    assert {:ok, "during"} = :gen_tcp.recv(client, 6, 1_000)

    send(previous, :release)
    assert_receive {:snapshot, :original, refreshed}, 1_000
    assert Process.alive?(events)
    assert Process.alive?(replacement)
    assert :ok = :gen_tcp.send(client, "overlap")
    assert {:ok, "overlap"} = :gen_tcp.recv(backend, 7, 1_000)

    send(refreshed, :release)
    assert_receive {:DOWN, ^monitor, :process, ^events, _}, 1_000
    await_status(server, port, "listening")
    assert :ok = :gen_tcp.send(backend, "after")
    assert {:ok, "after"} = :gen_tcp.recv(client, 5, 1_000)
    assert {:ok, next} = connect(port)
    assert {:ok, next_backend} = :gen_tcp.accept(upstream, 1_000)
    :gen_tcp.close(next)
    :gen_tcp.close(next_backend)

    Agent.update(control, &%{&1 | hold: false, inventory: {:error, :inventory_unavailable}})
    send(replacement, :change)
    assert {:error, :closed} = :gen_tcp.recv(client, 0, 1_000)
    assert {:error, :econnrefused} = connect(port)
  end

  test "scheduled replacement revokes when it observes a different engine incarnation" do
    port = unused_port()
    {server, control, events} = start_forwarding(port, interval: 60_000)
    upstream = attach_upstream(control)
    send(events, :ready)
    await_status(server, port, "listening")
    assert {:ok, client} = connect(port)
    assert {:ok, _} = :gen_tcp.accept(upstream, 1_000)

    Agent.update(control, &%{&1 | identity: :new_engine})
    send(server, {:event_renew, events})
    assert_receive {:subscription, :new_engine, replacement}, 1_000
    send(replacement, :ready)

    assert {:error, :closed} = :gen_tcp.recv(client, 0, 1_000)
    assert {:error, :econnrefused} = connect(port)

    assert %{state: "unavailable", reason: "engine_replaced", listeners: []} =
             Forwarding.status(server)
  end

  test "enforces the session cap and closes a listener when a distinct mapping becomes ambiguous" do
    port = unused_port()
    {server, control, events} = start_forwarding(port)
    upstream = attach_upstream(control)
    send(events, :ready)
    await_status(server, port, "listening")

    for _ <- 1..2 do
      assert {:ok, _} = connect(port)
      assert {:ok, _} = :gen_tcp.accept(upstream, 1_000)
    end

    assert {:ok, excess} = connect(port)
    assert {:error, :closed} = :gen_tcp.recv(excess, 0, 1_000)
    assert {:error, :timeout} = :gen_tcp.accept(upstream, 100)

    duplicate =
      Inventory.parse([
        container(@first, [binding(port, 5432)]),
        container(@second, [binding(port, 8443)])
      ])

    Agent.update(control, &%{&1 | inventory: duplicate})
    send(events, :change)
    await_status(server, port, "conflict", "ambiguous_claim")
    assert {:error, :econnrefused} = connect(port)
  end

  test "does not exec a stale or newly ambiguous publication within the same engine generation" do
    port = unused_port()
    {:ok, inventory} = claims(port, @first)
    [claim] = inventory.ports[port]

    # The guest always reports the same engine image, instance and generation.
    # Only the exact Docker mapping is changed or joined by a second claim.
    config = engine_context()

    for rows <- [
          [container(@second, [binding(port, 5432)])],
          [container(@first, [binding(port, 5432)]), container(@second, [binding(port, 8443)])]
        ] do
      dockerd = FakeEngine.start!(self(), %{{"GET", "/containers/json"} => {200, rows}})

      {:ok, context} =
        ProductionSource.context(Map.put(config, :dialer, FakeEngine.dialer(dockerd)))

      assert context.identity == {@first, "engine-uuid", "engine-generation"}

      assert {:error, :publication_changed} =
               ProductionSource.dial(context, claim, System.monotonic_time(:millisecond) + 2_000)

      assert_receive {:engine, "GET", "/containers/json", ""}
      refute_received {:incus, "POST", "/1.0/instances/engine/exec", _, _}
    end
  end

  test "bounds conflict retries and rotates past occupied ports without replacing healthy sockets" do
    [first, second, free] =
      for(_ <- 1..3, do: listen({0, 0, 0, 0}))
      |> Enum.sort_by(&port/1)

    ports = [first_port, second_port, free_port] = Enum.map([first, second, free], &port/1)
    :gen_tcp.close(free)
    {server, control, events} = start_forwarding(first_port, interval: 60_000, bind_attempts: 1)

    mappings = Enum.map(ports, &binding(&1, 5432))
    Agent.update(control, &%{&1 | inventory: Inventory.parse([container(@first, mappings)])})
    send(events, :ready)

    assert eventually(fn ->
             listener_reasons(server) == [
               {first_port, "conflict", "port_in_use"},
               {second_port, "unavailable", "listener_pending"},
               {free_port, "unavailable", "listener_pending"}
             ]
           end)

    send(events, :change)

    assert eventually(fn ->
             listener_reasons(server) == [
               {first_port, "conflict", "port_in_use"},
               {second_port, "conflict", "port_in_use"},
               {free_port, "unavailable", "listener_pending"}
             ]
           end)

    send(events, :change)

    assert eventually(fn ->
             listener_reasons(server) == [
               {first_port, "conflict", "port_in_use"},
               {second_port, "conflict", "port_in_use"},
               {free_port, "listening", nil}
             ]
           end)

    %{acceptor: healthy} = :sys.get_state(server).listeners[free_port]
    :gen_tcp.close(first)
    send(events, :change)
    assert eventually(fn -> {first_port, "listening", nil} in listener_reasons(server) end)
    assert :sys.get_state(server).listeners[free_port].acceptor == healthy
  end

  defp listener_reasons(server),
    do: Enum.map(Forwarding.status(server).listeners, &{&1.port, &1.status, &1[:reason]})

  defp engine_context do
    number = System.unique_integer([:positive])
    socket = Path.join(System.tmp_dir!(), "forward-incus-#{number}.sock")

    IncusBackend.start!(socket, self(),
      script: fn
        %{method: "GET", path: "/1.0/instances/engine"} ->
          {:sync,
           %{
             "name" => "engine",
             "status" => "Running",
             "config" => %{
               "volatile.base_image" => @first,
               "volatile.uuid" => "engine-uuid",
               "volatile.uuid.generation" => "engine-generation"
             }
           }}

        _ ->
          nil
      end
    )

    catalog = %EngineCatalog{
      id: "fixture",
      fingerprint: @first,
      archive_name: "fixture.tar",
      archive_url: "https://example.invalid",
      archive_bytes: 1,
      docker_version: "29.10.0",
      helper_path: "/usr/local/libexec/opsmaru/exec-socket-bridge",
      helper_sha256: @second,
      lock_sha256: @second,
      build: %{},
      loopback_tcp: true
    }

    %{
      incus_socket: socket,
      owner_key: "forwarding-fixture-#{number}",
      catalog: fn -> {:ok, catalog} end
    }
  end

  defp start_forwarding(port, overrides \\ []) do
    test = self()

    {:ok, control} =
      Agent.start_link(fn ->
        %{
          test: test,
          policy: :enabled,
          identity: :original,
          hold: false,
          inventory: claims(port, @first)
        }
      end)

    server =
      start_supervised!(
        {Forwarding,
         Keyword.merge(
           [name: nil, source: Source, config: control, interval: 150, session_limit: 2],
           overrides
         )}
      )

    assert_receive {:subscription, :original, events}, 500
    {server, control, events}
  end

  defp claims(port, id), do: Inventory.parse([container(id, [binding(port, 5432)])])

  defp native_claims(port) do
    Forwarding.Native.parse([
      %{
        container_id: @second,
        instance: "oc-" <> @second,
        instance_uuid: "native-uuid",
        instance_generation: "native-generation",
        ports: [binding(port, 5432)]
      }
    ])
  end

  defp container(id, ports), do: %{"State" => "running", "Id" => id, "Ports" => ports}

  defp binding(port, private, ip \\ "127.0.0.1", protocol \\ "tcp"),
    do: %{"PublicPort" => port, "PrivatePort" => private, "IP" => ip, "Type" => protocol}

  defp attach_upstream(control) do
    upstream = listen(@loopback)
    Agent.update(control, &Map.put(&1, :upstream, port(upstream)))
    upstream
  end

  defp connect(port),
    do: :gen_tcp.connect(@loopback, port, [:binary, active: false, exit_on_close: false], 500)

  defp listen(ip) do
    {:ok, socket} =
      :gen_tcp.listen(0, [:binary, active: false, exit_on_close: false, ip: ip, reuseaddr: true])

    socket
  end

  defp port(socket) do
    {:ok, port} = :inet.port(socket)
    port
  end

  defp unused_port do
    socket = listen(@loopback)
    port = port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp await_status(server, port, status, reason \\ nil) do
    assert eventually(fn ->
             for(
               row <- Forwarding.status(server).listeners,
               do: {row.port, row.status, row[:reason]}
             ) ==
               [{port, status, reason}]
           end)
  end

  defp eventually(check, attempts \\ 100)
  defp eventually(check, 0), do: check.()

  defp eventually(check, attempts) do
    if check.() do
      true
    else
      Process.sleep(20)
      eventually(check, attempts - 1)
    end
  end
end
