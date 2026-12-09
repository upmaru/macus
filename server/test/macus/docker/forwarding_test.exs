defmodule Macus.Docker.ForwardingTest do
  use ExUnit.Case, async: true

  alias Macus.Docker.Forwarding
  alias Macus.Docker.Forwarding.Inventory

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
        :ready -> notify.(:ready)
        :change -> notify.(:changed)
        :drop -> exit(:normal)
      end

      event_loop(notify)
    end

    def dial(context, port, _deadline) do
      %{test: test, upstream: upstream} = Agent.get(context.control, & &1)
      send(test, {:dial, context.identity, port})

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
    assert_receive {:dial, :original, ^port}, 500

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
    assert_receive {:dial, :replacement, ^port}, 1_000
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

  defp start_forwarding(port) do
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
         [
           name: nil,
           source: Source,
           config: control,
           interval: 150,
           session_limit: 2
         ]}
      )

    assert_receive {:subscription, :original, events}, 500
    {server, control, events}
  end

  defp claims(port, id), do: Inventory.parse([container(id, [binding(port, 5432)])])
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
