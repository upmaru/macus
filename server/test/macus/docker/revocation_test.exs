defmodule Macus.Docker.RevocationTest do
  use ExUnit.Case, async: true

  alias Macus.Docker.{Peer, Revocation}
  alias Macus.Proxy.Trust
  alias Macus.TestSupport.{AuthFixtures, DexFixtures, TLSIdentity}

  setup do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state, uid} = AuthFixtures.state!(root)
    certs = Path.join(root, "certs")
    File.mkdir!(certs)
    File.chmod!(certs, 0o700)

    store = %{state: %Macus.Configuration{state_dir: state}, uid: uid}
    admin = TLSIdentity.self_signed(certs, "admin")
    docker = TLSIdentity.self_signed(certs, "docker")
    kept = TLSIdentity.self_signed(certs, "kept")
    now = DateTime.utc_now()

    write!(Trust.path(store.state), [Trust.entry(admin.der, "admin", "", now)])

    write!(Trust.path(store.state, "docker"), [
      Trust.entry(docker.der, "docker", "", now, "docker"),
      Trust.entry(kept.der, "kept", "", now, "docker")
    ])

    registry = :"docker_relays_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})

    %{store: store, registry: registry, admin: admin, docker: docker, kept: kept}
  end

  defp write!(path, entries) do
    entries = Enum.map(entries, &Map.delete(&1, "scopes"))
    File.write!(path, Jason.encode!(%{"schema_version" => 1, "certificates" => entries}))
    File.chmod!(path, 0o600)
  end

  defp peer!(context, identity) do
    {:ok, peer} = Peer.resolve(context.store, identity.der, DateTime.utc_now())
    peer
  end

  # A stand-in raw relay: registered under its peer as the library's raw
  # relays are (a nil exchange), running until cancelled.
  defp relay!(registry, key) do
    test = self()

    pid =
      spawn(fn ->
        {:ok, _} = Registry.register(registry, key, nil)
        send(test, {:registered, self()})
        Process.sleep(:infinity)
      end)

    assert_receive {:registered, ^pid}
    Process.monitor(pid)
    pid
  end

  defp start!(context, opts \\ []) do
    store = Keyword.get(opts, :store, fn -> {:ok, context.store} end)

    start_supervised!(
      {Revocation,
       Keyword.merge(
         [registry: context.registry, store: store, name: nil, interval: 2_000],
         opts
       )}
    )
  end

  defp delete!(context, identity) do
    fingerprint = Trust.fingerprint(identity.der)

    {:ok, :deleted} =
      Trust.update(
        context.store,
        &{:ok, Enum.reject(&1, fn entry -> entry["fingerprint"] == fingerprint end), :deleted}
      )
  end

  test "a removed certificate's streams end within the revocation bound", context do
    docker = peer!(context, context.docker)
    kept = peer!(context, context.kept)
    first = relay!(context.registry, docker)
    second = relay!(context.registry, docker)
    other = relay!(context.registry, kept)
    start!(context)

    delete!(context, context.docker)
    started = System.monotonic_time(:millisecond)

    assert_receive {:DOWN, _, :process, ^first, {:shutdown, :cancelled}}, 5_000
    assert_receive {:DOWN, _, :process, ^second, {:shutdown, :cancelled}}, 5_000
    assert System.monotonic_time(:millisecond) - started < 5_000

    # Another certificate's stream is untouched.
    refute_received {:DOWN, _, :process, ^other, _}
    assert Process.alive?(other)
  end

  test "a sweep keeps valid peers and cancels each revoked key once", context do
    docker = peer!(context, context.docker)
    kept = peer!(context, context.kept)
    relay!(context.registry, docker)
    relay!(context.registry, kept)
    server = start!(context)

    assert Revocation.sweep(server) == []
    delete!(context, context.docker)
    assert Revocation.sweep(server) == [docker]
    assert_receive {:DOWN, _, :process, _, {:shutdown, :cancelled}}, 5_000
    assert Revocation.sweep(server) == []
  end

  test "a sweep skips a key whose relay has ended but is still registered", context do
    docker = peer!(context, context.docker)
    relay = relay!(context.registry, docker)
    server = start!(context)
    delete!(context, context.docker)

    # Hold the registry's partition so the ended relay's entry outlives it,
    # as it does briefly after every relay exits.
    [{_, partition, _, _}] = Supervisor.which_children(context.registry)
    :sys.suspend(partition)
    on_exit(fn -> if Process.alive?(partition), do: :sys.resume(partition) end)
    Process.exit(relay, :kill)
    assert_receive {:DOWN, _, :process, ^relay, :killed}

    assert Registry.lookup(context.registry, docker) != []
    assert Revocation.sweep(server) == []
    :sys.resume(partition)
  end

  test "a sweep reads trust once however many peers stream", context do
    docker = peer!(context, context.docker)
    kept = peer!(context, context.kept)
    for _ <- 1..3, key <- [docker, kept], do: relay!(context.registry, key)
    reads = :counters.new(1, [])

    server =
      start!(context,
        store: fn ->
          :counters.add(reads, 1, 1)
          {:ok, context.store}
        end
      )

    assert Revocation.sweep(server) == []
    assert :counters.get(reads, 1) == 1

    # No registered stream, no read.
    stop_supervised!(Revocation)
    stop_supervised!(context.registry)
    start_supervised!({Registry, keys: :duplicate, name: context.registry})
    server = start!(context, store: fn -> :counters.add(reads, 1, 1) && {:ok, context.store} end)
    assert Revocation.sweep(server) == []
    assert :counters.get(reads, 1) == 1
  end

  test "an expired certificate's streams end", context do
    docker = peer!(context, context.docker)
    relay = relay!(context.registry, docker)
    later = DateTime.add(DateTime.utc_now(), 3 * 365 * 86_400)
    server = start!(context, clock: fn -> later end)

    assert docker in Revocation.sweep(server)
    assert_receive {:DOWN, _, :process, ^relay, {:shutdown, :cancelled}}, 5_000
  end

  test "an Incus client, a forged peer and a stray key are cancelled", context do
    admin = %Peer{
      fingerprint: Trust.fingerprint(context.admin.der),
      certificate: context.admin.der
    }

    forged = %Peer{
      fingerprint: Trust.fingerprint(context.kept.der),
      certificate: context.docker.der
    }

    relays = for key <- [admin, forged, "stray"], do: relay!(context.registry, key)
    server = start!(context)

    assert Enum.sort(Revocation.sweep(server)) == Enum.sort([admin, forged, "stray"])

    for relay <- relays,
        do: assert_receive({:DOWN, _, :process, ^relay, {:shutdown, :cancelled}}, 5_000)
  end

  test "an unreadable or unavailable trust store cancels every stream", context do
    kept = relay!(context.registry, peer!(context, context.kept))
    File.chmod!(Trust.path(context.store.state, "docker"), 0o644)
    server = start!(context)

    assert [_] = Revocation.sweep(server)
    assert_receive {:DOWN, _, :process, ^kept, {:shutdown, :cancelled}}, 5_000

    File.chmod!(Trust.path(context.store.state, "docker"), 0o600)
    docker = relay!(context.registry, peer!(context, context.docker))
    stop_supervised!(Revocation)
    server = start!(context, store: fn -> :error end)

    assert [_] = Revocation.sweep(server)
    assert_receive {:DOWN, _, :process, ^docker, {:shutdown, :cancelled}}, 5_000
  end

  test "a stopped registry is not an error", context do
    server = start!(context)
    stop_supervised!(context.registry)
    assert Revocation.sweep(server) == []
  end

  test "the sweep interval stays inside the revocation bound", context do
    Process.flag(:trap_exit, true)

    assert {:error, {%ArgumentError{}, _}} =
             Revocation.start_link(registry: context.registry, name: nil, interval: 5_000)
  end
end
