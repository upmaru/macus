defmodule Macus.Proxy.TrustCacheTest do
  # The trust process and its snapshot table are global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Macus.Configuration
  alias Macus.Proxy.{Host, Trust}
  alias Macus.TestSupport.{DexFixtures, TLSIdentity}
  alias Opsmaru.Incus.Gateway.Request

  @event [:macus, :proxy, :trust, :lookup]

  setup do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)

    state = Path.join(root, "state")
    gateway = Path.join(state, "server")
    File.mkdir_p!(gateway)
    File.chmod!(state, 0o700)
    File.chmod!(gateway, 0o700)
    uid = File.stat!(state).uid

    certs = Path.join(root, "certs")
    File.mkdir!(certs)
    File.chmod!(certs, 0o700)
    admin = TLSIdentity.self_signed(certs, "admin")
    laptop = TLSIdentity.self_signed(certs, "laptop")

    store = %{state: %Configuration{state_dir: state}, uid: uid}
    now = DateTime.utc_now()

    entries = [
      Trust.entry(admin.der, "admin", "", now),
      Trust.entry(laptop.der, "laptop", "", now)
    ]

    write_store!(Trust.path(store.state), entries)

    test = self()
    id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        id,
        @event ++ [:stop],
        fn _event, measurements, metadata, _ -> send(test, {:lookup, measurements, metadata}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(id) end)

    %{
      root: root,
      state: state,
      gateway: gateway,
      store: store,
      admin: admin,
      laptop: laptop,
      key: {gateway, uid}
    }
  end

  defp write_store!(path, entries) do
    File.write!(path, Jason.encode!(%{"schema_version" => 1, "certificates" => entries}))
    File.chmod!(path, 0o600)
  end

  defp stored(entries),
    do: Jason.encode!(%{"schema_version" => 1, "certificates" => entries})

  # Waits until the wall clock is past every file time in the gateway
  # directory, so the next load is settled.
  defp settle!(context) do
    latest =
      context.gateway
      |> File.ls!()
      |> Enum.map(&File.lstat!(Path.join(context.gateway, &1), time: :posix))
      |> Enum.flat_map(&[&1.mtime, &1.ctime])
      |> Enum.max(fn -> 0 end)

    wait = (latest + 1) * 1000 - System.os_time(:millisecond) + 20
    if wait > 0, do: Process.sleep(wait)
  end

  defp lookup(context, identity, scope \\ "incus"),
    do: Trust.lookup(context.store, identity.der, DateTime.utc_now(), scope)

  defp cache!(context) do
    [{_, entry}] = :ets.lookup(Trust, context.key)
    entry
  end

  defp cached_fingerprints(context) do
    {:ok, snapshot} = cache!(context).result
    snapshot |> Map.keys() |> Enum.sort()
  end

  defp revalidate! do
    send(Trust, :revalidate)
    :sys.get_state(Trust)
  end

  defp await_queue!(pid, length, attempts \\ 200) do
    {:message_queue_len, queued} = Process.info(pid, :message_queue_len)

    cond do
      queued >= length ->
        :ok

      attempts == 0 ->
        flunk("the burst never queued its reloads")

      true ->
        Process.sleep(10)
        await_queue!(pid, length, attempts - 1)
    end
  end

  defp count_loads(pid, count \\ 0) do
    receive do
      {:trace, ^pid, :call, {Trust, :read_snapshot, _}} -> count_loads(pid, count + 1)
    after
      100 -> count
    end
  end

  defp last_lookup do
    receive do
      {:lookup, _measurements, metadata} -> last_lookup(metadata)
    after
      0 -> flunk("no lookup event")
    end
  end

  defp last_lookup(latest) do
    receive do
      {:lookup, _measurements, metadata} -> last_lookup(metadata)
    after
      0 -> latest
    end
  end

  describe "snapshot" do
    test "an unchanged store is answered from the snapshot", context do
      settle!(context)
      assert {:ok, _} = lookup(context, context.admin)
      assert %{cache: :reload, result: :ok} = last_lookup()
      loaded = cache!(context).loaded
      assert cache!(context).settled

      for _ <- 1..5, do: assert({:ok, _} = lookup(context, context.admin))
      assert %{cache: :hit, result: :ok} = last_lookup()
      assert {:ok, _} = Trust.snapshot(context.store)
      assert %{cache: :hit} = last_lookup()

      # No reload happened: the snapshot is the one first loaded.
      assert cache!(context).loaded == loaded
    end

    test "the first lookup runs the full check", context do
      # A group-writable state directory is an unsafe ancestor, which only
      # the full private-path check sees.
      File.chmod!(context.state, 0o770)
      on_exit(fn -> File.chmod(context.state, 0o700) end)

      assert lookup(context, context.admin) == {:error, :unauthenticated}
      assert %{cache: :reload, result: :error} = last_lookup()
      assert {:error, :unsafe} = cache!(context).result
    end

    test "update replaces the snapshot before it replies", context do
      settle!(context)
      assert {:ok, _} = lookup(context, context.laptop)
      laptop = Trust.fingerprint(context.laptop.der)
      admin = Trust.fingerprint(context.admin.der)

      assert {:ok, :deleted} =
               Trust.update(context.store, fn entries ->
                 {:ok, Enum.reject(entries, &(&1["fingerprint"] == laptop)), :deleted}
               end)

      # The snapshot no longer holds the laptop, before any lookup.
      assert cached_fingerprints(context) == [admin]
      assert lookup(context, context.laptop) == {:error, :unauthenticated}
      assert {:ok, _} = lookup(context, context.admin)
    end

    test "a certificate removed with update is refused by the host at once", context do
      request = %Request{
        protocol: :http,
        method: "GET",
        path: "/1.0/instances",
        query: "",
        peer: %{address: {198, 51, 100, 9}, port: 1, certificate: context.laptop.der}
      }

      config = %{store: context.store}
      settle!(context)
      assert {:ok, grant} = Host.authorize(request, config)
      assert Host.valid?(request, grant, config)
      assert %{cache: :hit} = last_lookup()

      laptop = Trust.fingerprint(context.laptop.der)

      assert {:ok, :deleted} =
               Trust.update(context.store, fn entries ->
                 {:ok, Enum.reject(entries, &(&1["fingerprint"] == laptop)), :deleted}
               end)

      refute Host.valid?(request, grant, config)
      assert Host.authorize(request, config) == {:error, :unauthenticated}
    end
  end

  describe "hand edits" do
    test "an in-place edit within the same second is seen on the next lookup", context do
      path = Trust.path(context.store.state)
      admin = Trust.fingerprint(context.admin.der)
      # The laptop's fingerprint with its first character changed: the same
      # size, so only the content differs.
      laptop = Trust.fingerprint(context.laptop.der)
      altered = if String.first(laptop) == "0", do: "1", else: "0"
      altered = altered <> String.slice(laptop, 1..-1//1)

      edited? =
        Enum.any?(1..3, fn _ ->
          # Start early in a second so the write, load and edit share it.
          Process.sleep(1000 - rem(System.os_time(:millisecond), 1000) + 10)
          entries = Jason.decode!(File.read!(path))["certificates"]
          File.write!(path, stored(entries))
          assert {:ok, _} = lookup(context, context.laptop)
          before = File.lstat!(path, time: :posix)

          bytes = File.read!(path)
          {offset, _} = :binary.match(bytes, laptop)
          {:ok, device} = :file.open(path, [:read, :write, :binary, :raw])
          :ok = :file.pwrite(device, offset, altered)
          :ok = :file.close(device)
          after_edit = File.lstat!(path, time: :posix)

          refused = lookup(context, context.laptop) == {:error, :unauthenticated}
          assert refused

          # Restore the laptop for another attempt.
          {:ok, device} = :file.open(path, [:read, :write, :binary, :raw])
          :ok = :file.pwrite(device, offset, laptop)
          :ok = :file.close(device)

          # The edit kept the stamp, so only the settled rule caught it.
          Map.take(before, [:inode, :size, :mtime, :ctime]) ==
            Map.take(after_edit, [:inode, :size, :mtime, :ctime])
        end)

      assert edited?, "the edit never shared its second with the load"
      assert {:ok, %{"fingerprint" => ^admin}} = lookup(context, context.admin)
    end

    test "an atomic replace is seen on the next lookup", context do
      path = Trust.path(context.store.state)
      settle!(context)
      assert {:ok, _} = lookup(context, context.laptop)
      assert cache!(context).settled

      admin = Trust.entry(context.admin.der, "admin", "", DateTime.utc_now())
      temporary = path <> ".edit"
      write_store!(temporary, [admin])
      File.rename!(temporary, path)

      assert lookup(context, context.laptop) == {:error, :unauthenticated}
      assert %{cache: :reload} = last_lookup()
      assert {:ok, _} = lookup(context, context.admin)
    end

    test "an edit to the docker store is seen on the next lookup", context do
      settle!(context)
      assert lookup(context, context.laptop, "docker") == {:error, :forbidden}

      laptop = Trust.fingerprint(context.laptop.der)

      write_store!(Trust.path(context.store.state), [
        Trust.entry(context.admin.der, "admin", "", DateTime.utc_now())
      ])

      write_store!(Trust.path(context.store.state, "docker"), [
        context.laptop.der
        |> Trust.entry("laptop", "", DateTime.utc_now(), "docker")
        |> Map.delete("scopes")
      ])

      assert {:ok, %{"fingerprint" => ^laptop}} = lookup(context, context.laptop, "docker")
    end
  end

  describe "an unsafe store trusts nothing" do
    setup context do
      settle!(context)
      assert {:ok, _} = lookup(context, context.admin)
      assert cache!(context).settled
      :ok
    end

    test "a trust file readable by others", context do
      path = Trust.path(context.store.state)
      File.chmod!(path, 0o644)
      assert lookup(context, context.admin) == {:error, :unauthenticated}
      assert lookup(context, context.laptop) == {:error, :unauthenticated}

      File.chmod!(path, 0o600)
      assert {:ok, _} = lookup(context, context.admin)
    end

    test "a trust file replaced by a symbolic link", context do
      path = Trust.path(context.store.state)
      target = Path.join(context.root, "elsewhere.json")
      File.rename!(path, target)
      File.ln_s!(target, path)

      assert lookup(context, context.admin) == {:error, :unauthenticated}
    end

    test "a malformed trust file", context do
      path = Trust.path(context.store.state)
      File.write!(path, "{\"schema_version\": 1, \"certificates\": [{}]}")
      assert lookup(context, context.admin) == {:error, :unauthenticated}
    end

    test "a fingerprint in both files", context do
      write_store!(Trust.path(context.store.state, "docker"), [
        context.admin.der
        |> Trust.entry("admin", "", DateTime.utc_now(), "docker")
        |> Map.delete("scopes")
      ])

      assert lookup(context, context.admin) == {:error, :unauthenticated}
    end

    test "a group-writable gateway directory", context do
      File.chmod!(context.gateway, 0o770)
      on_exit(fn -> File.chmod(context.gateway, 0o700) end)

      assert lookup(context, context.admin) == {:error, :unauthenticated}
      assert Trust.snapshot(context.store) == {:error, :unsafe}
    end

    test "an unsafe ancestor, at the next revalidation", context do
      File.chmod!(context.state, 0o770)
      on_exit(fn -> File.chmod(context.state, 0o700) end)

      # Per-lookup stamps do not cover the ancestors.
      assert {:ok, _} = lookup(context, context.admin)
      assert %{cache: :hit} = last_lookup()

      revalidate!()
      assert lookup(context, context.admin) == {:error, :unauthenticated}

      File.chmod!(context.state, 0o700)
      revalidate!()
      assert {:ok, _} = lookup(context, context.admin)
    end
  end

  describe "the trust process" do
    test "revalidation drops a store whose gateway directory is gone", context do
      assert {:ok, _} = lookup(context, context.admin)
      assert [_] = :ets.lookup(Trust, context.key)

      File.rm_rf!(context.state)
      revalidate!()
      assert :ets.lookup(Trust, context.key) == []
    end

    test "a burst of lookups after one change shares one reload", context do
      path = Trust.path(context.store.state)
      settle!(context)
      assert {:ok, _} = lookup(context, context.laptop)
      assert cache!(context).settled

      # Hold the process so every lookup in the burst sees the change and
      # queues its reload before any reload runs.
      pid = GenServer.whereis(Trust)
      :sys.suspend(pid)
      on_exit(fn -> if Process.alive?(pid), do: :sys.resume(pid) end)

      admin = Trust.entry(context.admin.der, "admin", "", DateTime.utc_now())
      temporary = path <> ".edit"
      write_store!(temporary, [admin])
      File.rename!(temporary, path)

      callers = 8
      burst = for _ <- 1..callers, do: Task.async(fn -> lookup(context, context.laptop) end)

      await_queue!(pid, callers)

      # Count the full loads the process runs once it is released.
      :erlang.trace_pattern({Trust, :read_snapshot, 1}, true, [:local])
      1 = :erlang.trace(pid, true, [:call, {:tracer, self()}])

      on_exit(fn ->
        :erlang.trace_pattern({Trust, :read_snapshot, 1}, false, [:local])
      end)

      :sys.resume(pid)
      results = Task.await_many(burst)
      :sys.get_state(pid)
      :erlang.trace(pid, false, [:call])
      :erlang.trace_pattern({Trust, :read_snapshot, 1}, false, [:local])

      loads = count_loads(pid)

      assert results == List.duplicate({:error, :unauthenticated}, callers)
      assert loads == 1
      assert {:ok, _} = lookup(context, context.admin)
    end

    test "a process that does not answer trusts nothing", context do
      assert {:ok, _} = lookup(context, context.admin)
      :sys.suspend(Trust)
      on_exit(fn -> :sys.resume(Trust) end)

      # The changed ctime forces a reload, which cannot be answered.
      File.touch!(Trust.path(context.store.state))
      started = System.monotonic_time(:millisecond)

      log =
        capture_log(fn ->
          assert lookup(context, context.admin) == {:error, :unauthenticated}
        end)

      assert System.monotonic_time(:millisecond) - started >= 5_000
      assert log =~ "cache: reload"
      assert %{cache: :reload, result: :error} = last_lookup()
      :sys.resume(Trust)
    end

    test "without the process, lookups read the files directly", context do
      :ok = Supervisor.terminate_child(Macus.Supervisor, Trust)
      on_exit(fn -> Supervisor.restart_child(Macus.Supervisor, Trust) end)

      assert {:ok, _} = lookup(context, context.admin)
      assert %{cache: :uncached, result: :ok} = last_lookup()
      assert {:ok, _} = Supervisor.restart_child(Macus.Supervisor, Trust)
    end
  end

  describe "measurement" do
    test "events name the cache and result, never the certificate", context do
      assert {:ok, _} = lookup(context, context.admin)
      assert lookup(context, context.laptop, "docker") == {:error, :forbidden}
      assert Trust.lookup(context.store, context.admin.der, DateTime.utc_now()) |> elem(0) == :ok

      events =
        Stream.repeatedly(fn -> receive do: ({:lookup, m, md} -> {m, md}), after: (0 -> nil) end)

      events = Enum.take_while(events, & &1)
      assert length(events) == 3

      for {measurements, metadata} <- events do
        assert is_integer(measurements.duration)

        assert metadata |> Map.keys() |> Enum.sort() |> Kernel.--([:scope]) ==
                 [:cache, :result, :telemetry_span_context]
      end

      assert [%{scope: "incus"}, %{scope: "docker", result: :error}, without] =
               Enum.map(events, &elem(&1, 1))

      refute Map.has_key?(without, :scope)
    end

    test "a lookup over 250 ms is logged without identifying the certificate", context do
      assert {:ok, _} = lookup(context, context.admin)
      File.touch!(Trust.path(context.store.state))
      :sys.suspend(Trust)
      on_exit(fn -> :sys.resume(Trust) end)
      spawn(fn -> Process.sleep(300) && :sys.resume(Trust) end)

      log =
        capture_log(fn ->
          assert {:ok, _} = lookup(context, context.admin)
        end)

      assert log =~ ~r/gateway trust lookup took \d+ ms \(cache: reload, scope: incus\)/
      refute log =~ Trust.fingerprint(context.admin.der)
      refute log =~ context.state
    end

    test "a fast lookup is not logged", context do
      assert {:ok, _} = lookup(context, context.admin)
      assert_received {:lookup, _, _}
      log = capture_log(fn -> assert {:ok, _} = lookup(context, context.admin) end)
      assert_received {:lookup, %{duration: duration}, _}
      # A busy machine can make this one slow too, and then it is logged.
      slow? = System.convert_time_unit(duration, :native, :millisecond) > 250
      assert log =~ "gateway trust lookup" == slow?
    end
  end
end
