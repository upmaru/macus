defmodule Macus.Docker.ForwardingTest do
  use ExUnit.Case, async: true

  alias Macus.Docker.{Engine, Forwarding}
  alias Macus.Docker.Forwarding.{Inventory, Native}
  alias Macus.GuestLoopback
  alias Macus.TestSupport.IncusBackend
  alias Opsmaru.Containers.Native, as: Containers
  alias Opsmaru.Containers.Native.{Container, NetworkRegistry, Ports, Target}
  alias Opsmaru.Containers.Nested.Target, as: EngineTarget
  alias Opsmaru.Incus

  @first String.duplicate("a", 64)
  @second String.duplicate("b", 64)
  @loopback {127, 0, 0, 1}

  defmodule Source do
    alias Macus.Docker.Forwarding.Relay
    alias Opsmaru.Containers.Transport.Stream

    def policy(control), do: Agent.get(control, & &1.policy)

    def snapshot(control) do
      state = Agent.get(control, & &1)
      send(state.test, {:snapshot, self()})

      if state.hold do
        receive do
          :release -> :ok
        end
      end

      case state.inventory do
        {:ok, inventory} -> {:ok, %{control: control}, inventory}
        error -> error
      end
    end

    def dial(context, %{port: port, container_id: id}, _deadline) do
      %{test: test, upstream: upstream} = Agent.get(context.control, & &1)
      send(test, {:dial, port, id})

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

  test "polls native inventory, retries a wildcard incumbent and revokes on disable" do
    incumbent = listen({0, 0, 0, 0})
    port = port(incumbent)
    {server, control} = start_forwarding(port, interval: 200)

    assert_receive {:snapshot, _}, 500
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

    upstream = attach_upstream(control)
    assert {:ok, client} = connect(port)
    assert_receive {:dial, ^port, @first}, 500
    assert {:ok, _} = :gen_tcp.accept(upstream, 1_000)

    Agent.update(control, &%{&1 | policy: :disabled})
    assert :ok = Forwarding.invalidate(server)
    assert %{state: "disabled", listeners: []} = Forwarding.status(server)
    assert {:error, :closed} = :gen_tcp.recv(client, 0, 1_000)
    assert {:error, :econnrefused} = connect(port)
  end

  test "disabled owner policy does not query native inventory on a mutation" do
    {server, control} = start_forwarding(unused_port(), policy_state: :disabled)

    Forwarding.native_changed(server)
    refute_receive {:snapshot, _}, 200

    Agent.update(control, &%{&1 | policy: :enabled})
    assert :ok = Forwarding.invalidate(server)
    assert_receive {:snapshot, _}, 500
  end

  test "relays binary bytes and independently propagates each half-close" do
    port = unused_port()
    {server, control} = start_forwarding(port)
    upstream = attach_upstream(control)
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

  test "keeps a relay on confirmed refresh and revokes it when inventory becomes unavailable" do
    port = unused_port()
    {server, control} = start_forwarding(port)
    upstream = attach_upstream(control)
    assert_receive {:snapshot, _}, 500
    await_status(server, port, "listening")
    {:ok, client} = connect(port)
    {:ok, backend} = :gen_tcp.accept(upstream, 1_000)

    Agent.update(control, &%{&1 | hold: true})
    Forwarding.native_changed(server)
    assert_receive {:snapshot, worker}, 500
    assert :ok = :gen_tcp.send(client, "before")
    assert {:ok, "before"} = :gen_tcp.recv(backend, 6, 1_000)

    # A mutation during an outstanding snapshot must get a subsequent read.
    Agent.update(control, fn state ->
      %{state | hold: false, inventory: {:error, :native_inventory_unavailable}}
    end)

    Forwarding.native_changed(server)
    assert :sys.get_state(server).pending
    send(worker, :release)
    assert_receive {:snapshot, _}, 500
    assert {:error, :closed} = :gen_tcp.recv(client, 0, 1_000)
    assert {:error, :econnrefused} = connect(port)

    assert %{state: "unavailable", reason: "native_inventory_unavailable", listeners: []} =
             Forwarding.status(server)
  end

  test "a new native instance generation revokes the old session on the same port" do
    port = unused_port()
    {server, control} = start_forwarding(port)
    upstream = attach_upstream(control)
    await_status(server, port, "listening")
    assert {:ok, client} = connect(port)
    assert {:ok, _} = :gen_tcp.accept(upstream, 1_000)

    Agent.update(control, &%{&1 | inventory: claims(port, @first, "replacement")})
    Forwarding.native_changed(server)

    assert {:error, :closed} = :gen_tcp.recv(client, 0, 1_000)
    await_status(server, port, "listening")
    assert {:ok, _} = connect(port)
    assert {:ok, _} = :gen_tcp.accept(upstream, 1_000)

    Agent.update(control, &%{&1 | inventory: Native.parse([])})
    Forwarding.native_changed(server)
    assert eventually(fn -> Forwarding.status(server).listeners == [] end)
    assert {:error, :econnrefused} = connect(port)
  end

  test "policy invalidation fences an in-flight snapshot and queued mutations" do
    port = unused_port()
    {server, control} = start_forwarding(port, hold: true)
    assert_receive {:snapshot, stale}, 500
    monitor = Process.monitor(stale)

    Agent.update(control, &%{&1 | policy: :disabled})
    assert :ok = Forwarding.invalidate(server)
    assert_receive {:DOWN, ^monitor, :process, ^stale, _}, 1_000

    {:ok, previously_confirmed} = claims(port, @first)
    send(server, {:snapshot, stale, {:ok, %{control: control}, previously_confirmed}})
    Forwarding.native_changed(server)
    refute_receive {:snapshot, _}, 200
    assert %{state: "disabled", listeners: []} = Forwarding.status(server)
    assert {:error, :econnrefused} = connect(port)
  end

  test "enforces the session cap and closes a listener when a distinct mapping becomes ambiguous" do
    port = unused_port()
    {server, control} = start_forwarding(port)
    upstream = attach_upstream(control)
    await_status(server, port, "listening")

    for _ <- 1..2 do
      assert {:ok, _} = connect(port)
      assert {:ok, _} = :gen_tcp.accept(upstream, 1_000)
    end

    assert {:ok, excess} = connect(port)
    assert {:error, :closed} = :gen_tcp.recv(excess, 0, 1_000)
    assert {:error, :timeout} = :gen_tcp.accept(upstream, 100)

    duplicate =
      Native.parse([
        native_row(@first, [binding(port, 5432)]),
        native_row(@second, [binding(port, 8443)])
      ])

    Agent.update(control, &%{&1 | inventory: duplicate})
    Forwarding.native_changed(server)
    await_status(server, port, "conflict", "ambiguous_claim")
    assert {:error, :econnrefused} = connect(port)
  end

  test "Native.dial rejects a replaced publication before connecting to the guest" do
    {context, claim, listener, instances} = native_dial_fixture()
    Agent.update(instances, fn _ -> [native_instance(claim.port, "replacement")] end)

    deadline = System.monotonic_time(:millisecond) + 2_000
    assert {:error, :publication_changed} = Native.dial(context, claim, deadline)
    assert_receive {:incus, "GET", "/1.0/instances", _, _}
    assert {:error, :timeout} = :gen_tcp.accept(listener, 100)
  end

  test "Native.dial closes the opened guest socket when the publication vanishes at ACK" do
    {context, claim, listener, instances} = native_dial_fixture()
    port = claim.port

    guest =
      Task.async(fn ->
        assert {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        assert {:ok, <<^port::16>>} = :gen_tcp.recv(socket, 2, 2_000)

        Agent.update(instances, fn _ -> [] end)

        assert :ok = :gen_tcp.send(socket, <<0>>)
        assert {:error, :closed} = :gen_tcp.recv(socket, 0, 2_000)
      end)

    deadline = System.monotonic_time(:millisecond) + 3_000
    assert {:error, :publication_changed} = Native.dial(context, claim, deadline)
    assert_receive {:incus, "GET", "/1.0/instances", _, _}
    assert_receive {:incus, "GET", "/1.0/instances", _, _}
    Task.await(guest)
  end

  test "shared guest connection consumes the acknowledgement before passing bytes" do
    {path, listener} = guest_listener()

    proxy =
      Task.async(fn ->
        for {port, response} <- [{0, <<0>>}, {55_432, <<0, 1, 2>>}, {1, <<1>>}] do
          assert {:ok, socket} = :gen_tcp.accept(listener, 1_000)
          assert {:ok, <<^port::16>>} = :gen_tcp.recv(socket, 2, 1_000)
          assert :ok = :gen_tcp.send(socket, response)
          :gen_tcp.close(socket)
        end
      end)

    deadline = System.monotonic_time(:millisecond) + 2_000
    assert {:ok, probe} = GuestLoopback.connect(path, 0, deadline)
    assert :ok = :gen_tcp.close(probe)
    assert {:ok, data} = GuestLoopback.connect(path, 55_432, deadline)
    assert {:ok, <<1, 2>>} = :gen_tcp.recv(data, 2, 1_000)
    assert {:error, :guest_loopback_unavailable} = GuestLoopback.connect(path, 1, deadline)
    Task.await(proxy)
  end

  test "bounds conflict retries and rotates past occupied ports without replacing healthy sockets" do
    [first, second, free] =
      for(_ <- 1..3, do: listen({0, 0, 0, 0}))
      |> Enum.sort_by(&port/1)

    ports = [first_port, second_port, free_port] = Enum.map([first, second, free], &port/1)
    :gen_tcp.close(free)

    {server, _control} =
      start_forwarding(first_port,
        bind_attempts: 1,
        inventory: Native.parse([native_row(@first, Enum.map(ports, &binding(&1, 5432)))])
      )

    assert eventually(fn ->
             listener_reasons(server) == [
               {first_port, "conflict", "port_in_use"},
               {second_port, "unavailable", "listener_pending"},
               {free_port, "unavailable", "listener_pending"}
             ]
           end)

    Forwarding.native_changed(server)

    assert eventually(fn ->
             listener_reasons(server) == [
               {first_port, "conflict", "port_in_use"},
               {second_port, "conflict", "port_in_use"},
               {free_port, "unavailable", "listener_pending"}
             ]
           end)

    Forwarding.native_changed(server)

    assert eventually(fn ->
             listener_reasons(server) == [
               {first_port, "conflict", "port_in_use"},
               {second_port, "conflict", "port_in_use"},
               {free_port, "listening", nil}
             ]
           end)

    %{acceptor: healthy} = :sys.get_state(server).listeners[free_port]
    :gen_tcp.close(first)
    Forwarding.native_changed(server)
    assert eventually(fn -> {first_port, "listening", nil} in listener_reasons(server) end)
    assert :sys.get_state(server).listeners[free_port].acceptor == healthy
  end

  defp native_dial_fixture do
    port = 55_433
    {socket, listener} = guest_listener()
    instances = start_supervised!({Agent, fn -> [native_instance(port, "original")] end})
    incus_socket = Path.rootname(socket) <> "-i.sock"

    IncusBackend.start!(incus_socket, self(),
      extensions: ~w(instances projects),
      script: fn
        %{method: "GET", path: "/1.0/projects/macus-containers"} ->
          {:sync,
           %{
             "name" => "macus-containers",
             "config" => %{
               "features.networks" => "false",
               "restricted" => "true",
               "restricted.devices.nic" => "managed",
               "restricted.devices.proxy" => "allow",
               "restricted.networks.access" => "incusbr0"
             }
           }}

        %{method: "GET", path: "/1.0/instances", qs: query} ->
          assert URI.decode_query(query)["project"] == "macus-containers"
          {:sync, Agent.get(instances, & &1)}

        _ ->
          nil
      end
    )

    {connection, context} =
      Engine.connection(%{incus_socket: incus_socket, owner_key: "forwarding-" <> socket})

    assert {:ok, base} = Incus.connect(connection, context)
    client = Incus.project(base, "macus-containers")
    {:ok, registry} = NetworkRegistry.new(Incus.project(base, "default"), client)

    native = %Target{
      client: client,
      proxy_registry: registry,
      init: %{
        "aarch64" => %{path: "/fixture/native-init", sha256: Target.digests()["aarch64"]}
      }
    }

    target = %EngineTarget{
      client: Incus.project(base, "macus-docker"),
      instance: "engine",
      native: native
    }

    # Derive the saved claim from the same verified inventory used by production.
    assert {:ok, rows} = Containers.published_ports(target)
    assert_receive {:incus, "GET", "/1.0/instances", _, _}
    assert {:ok, %{ports: %{^port => [claim]}}} = Native.parse(rows)
    {%{target: target, socket: socket}, claim, listener, instances}
  end

  defp native_instance(port, generation) do
    entries = [
      %{
        "address" => "127.0.0.1",
        "container_port" => 5432,
        "protocol" => "tcp",
        "first" => port,
        "last" => port,
        "assigned" => port
      }
    ]

    config =
      Container.keys(%{
        id: @first,
        name: "postgres-fixture",
        created: ~U[2026-12-01 12:00:00Z],
        image_id: "sha256:" <> @second,
        image_ref: "postgres:fixture",
        labels: %{},
        config: %{},
        init: Target.digests()["aarch64"],
        autoremove: false
      })
      |> Map.merge(Ports.config(entries))
      |> Map.merge(%{"volatile.uuid" => "fixture-uuid", "volatile.uuid.generation" => generation})

    devices = Ports.devices(entries)

    %{
      "name" => Container.instance_name(@first),
      "status" => "Running",
      "config" => config,
      "devices" => devices,
      "expanded_devices" => devices
    }
  end

  defp guest_listener do
    path = Path.join(System.tmp_dir!(), "fwd-#{System.unique_integer([:positive])}.sock")
    on_exit(fn -> File.rm(path) end)

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ifaddr: {:local, String.to_charlist(path)}, active: false])

    {path, listener}
  end

  defp listener_reasons(server),
    do: Enum.map(Forwarding.status(server).listeners, &{&1.port, &1.status, &1[:reason]})

  defp start_forwarding(port, overrides \\ []) do
    test = self()

    {:ok, control} =
      Agent.start_link(fn ->
        %{
          test: test,
          policy: Keyword.get(overrides, :policy_state, :enabled),
          hold: Keyword.get(overrides, :hold, false),
          inventory: Keyword.get_lazy(overrides, :inventory, fn -> claims(port, @first) end)
        }
      end)

    server =
      start_supervised!(
        {Forwarding,
         Keyword.merge(
           [
             name: nil,
             native_source: Source,
             policy: fn source -> Agent.get(source, & &1.policy) end,
             config: control,
             interval: 60_000,
             session_limit: 2
           ],
           Keyword.take(overrides, [:interval, :bind_attempts])
         )}
      )

    {server, control}
  end

  defp claims(port, id, generation \\ "native-generation"),
    do: Native.parse([native_row(id, [binding(port, 5432)], generation)])

  defp native_row(id, ports, generation \\ "native-generation") do
    %{
      container_id: id,
      instance: "oc-" <> id,
      instance_uuid: "native-uuid",
      instance_generation: generation,
      ports: ports
    }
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
