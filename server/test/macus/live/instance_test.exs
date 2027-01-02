defmodule Macus.Live.InstanceTest do
  # The instance observer over a fixture runtime.sock (for incus_access),
  # the instances observer and the Incus backend fixture, whose exec
  # channels the test writes snapshots into. The observers, their registry
  # and the PubSub are global.
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias Macus.Live
  alias Macus.Live.{Observers, Subscription}
  alias Macus.Live.Instance, as: Source
  alias Macus.Live.Instance.Snapshot
  alias Macus.MCP.IncusHost
  alias Macus.TestSupport.{AuthFixtures, DexFixtures, IncusBackend, RuntimeEventsFixture}

  @instances %{
    {"default", "c1"} => %{
      "name" => "c1",
      "project" => "default",
      "type" => "container",
      "status" => "Running",
      "config" => %{}
    },
    {"default", "vm1"} => %{
      "name" => "vm1",
      "project" => "default",
      "type" => "virtual-machine",
      "status" => "Running",
      "config" => %{}
    },
    {"default", "off"} => %{
      "name" => "off",
      "project" => "default",
      "type" => "container",
      "status" => "Stopped",
      "config" => %{}
    },
    {"macus-containers", "docker-engine"} => %{
      "name" => "docker-engine",
      "project" => "macus-containers",
      "type" => "container",
      "status" => "Running",
      "config" => %{}
    }
  }

  @open %{"state" => "ready", "ready" => true, "phase" => "ready", "incus_access" => "open"}
  @upgrade_closed %{
    "state" => "ready",
    "ready" => true,
    "operation" => "upgrade",
    "phase" => "reading_inventory",
    "incus_access" => "closed"
  }

  setup do
    kill_observers()
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state_dir, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(state_dir, uid)
    {:ok, state} = Macus.Configuration.new(state_dir)

    host = Application.fetch_env(:macus, IncusHost)
    env = Application.fetch_env(:macus, Source)

    Application.put_env(:macus, IncusHost,
      owner_uid: uid,
      owner_key: "owner-key",
      ready: {__MODULE__, :ready?, []}
    )

    Application.put_env(:macus, Source, settle_ms: 100)

    on_exit(fn ->
      kill_observers()
      restore(IncusHost, host)
      restore(Source, env)
    end)

    {:ok, backend} =
      Agent.start_link(fn -> %{instances: @instances, exec: :ok, exit: nil, count: 0} end)

    IncusBackend.start!(Macus.Configuration.incus_socket(state), self(),
      extensions: ["instance_all_projects", "resources"],
      events: :quiet,
      script: &script(backend, &1)
    )

    daemon =
      start_supervised!({RuntimeEventsFixture, path: Macus.Configuration.runtime_socket(state)})

    %{daemon: daemon, backend: backend}
  end

  def ready?, do: true

  defp script(backend, %{method: "GET", path: "/1.0/instances", qs: qs}) do
    if qs =~ "all-projects=true",
      do: {:sync, Agent.get(backend, & &1.instances) |> Enum.sort() |> Enum.map(&elem(&1, 1))}
  end

  defp script(backend, %{method: "GET", path: "/1.0/instances/" <> name, qs: qs}) do
    project = URI.decode_query(qs)["project"] || "default"

    case Agent.get(backend, &Map.get(&1.instances, {project, name})) do
      nil -> {:error, 404, "Instance not found"}
      instance -> {:sync, instance}
    end
  end

  defp script(backend, %{method: "POST", path: "/1.0/instances/" <> _}) do
    case Agent.get_and_update(backend, &{&1, %{&1 | count: &1.count + 1}}) do
      %{exec: :ok, count: count} -> {:async, exec_operation(operation_id(count + 1))}
      %{exec: refusal} -> refusal
    end
  end

  defp script(backend, %{method: "GET", path: "/1.0/operations/" <> id}) do
    case Agent.get(backend, & &1.exit) do
      nil -> {:sync, exec_operation(id)}
      code -> {:sync, put_in(exec_operation(id, "Success", 200), ["metadata", "return"], code)}
    end
  end

  defp script(_backend, _request), do: nil

  defp operation_id(n),
    do: "e1000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")

  defp exec_operation(id, status \\ "Running", code \\ 103) do
    %{
      "id" => id,
      "class" => "websocket",
      "description" => "Executing command",
      "created_at" => "2026-12-07T00:00:00Z",
      "updated_at" => "2026-12-07T00:00:00Z",
      "status" => status,
      "status_code" => code,
      "resources" => %{"instances" => ["/1.0/instances/c1"]},
      "metadata" => %{"fds" => %{"0" => "s0", "1" => "s1", "2" => "s2", "control" => "sc"}},
      "may_cancel" => false,
      "err" => "",
      "location" => "none"
    }
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:macus, key, value)
  defp restore(key, :error), do: Application.delete_env(:macus, key)

  defp kill_observers do
    for source <- [Source, Macus.Live.Instances, Macus.Live.Runtime],
        {pid, _} <-
          Registry.select(Observers.Registry, [{{{source, :_}, :"$1", :_}, [], [{{:"$1", nil}}]}]) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  defp subscribe(key \\ {"default", "c1"}, opts \\ []),
    do: Live.subscribe(Source, key, Keyword.merge([backoff: 50, max_backoff: 100], opts))

  defp next(subscription) do
    topic = subscription.topic

    receive do
      {Macus.Live, ^topic, _, _, _} = message ->
        case Subscription.accept(subscription, message) do
          {:ok, subscription, entry} -> {subscription, entry}
          :ignore -> next(subscription)
        end
    after
      2_000 -> flunk("no entry")
    end
  end

  defp quiet(subscription, ms \\ 200) do
    topic = subscription.topic

    receive do
      {Macus.Live, ^topic, _, _, _} = message ->
        if match?({:ok, _, _}, Subscription.accept(subscription, message)),
          do: flunk("unexpected #{inspect(message)}"),
          else: quiet(subscription, ms)
    after
      ms -> :ok
    end
  end

  defp wait(check, attempts \\ 300) do
    cond do
      check.() ->
        :ok

      attempts == 0 ->
        flunk("condition not met")

      true ->
        Process.sleep(10)
        wait(check, attempts - 1)
    end
  end

  defp connected(daemon) do
    wait(fn -> RuntimeEventsFixture.streams(daemon) == 1 end)
    daemon
  end

  # The exec the observer started: its operation and its stdout and control
  # channels.
  defp exec(name \\ "c1") do
    assert_receive {:incus, "POST", "/1.0/instances/" <> ^name <> "/exec", qs, _}, 2_000
    assert_receive {:incus_channel_pid, operation, "s1", stdout}, 2_000
    %{operation: operation, stdout: stdout, qs: qs}
  end

  defp snapshot(exec, processes, cpu \\ "100 0 50 800 50") do
    body =
      Enum.join(
        ["H 100 4096 900", "S cpu  #{cpu} 0 0 0 0 0", "S cpu0 1 0 1 1", "S btime 1700000000"] ++
          Enum.map(processes, fn {pid, name} ->
            "P #{pid} (#{name}) S 1 #{pid} #{pid} 0 -1 0 0 0 0 0 100 50 0 0 20 0 1 0 500 1000 64 0" <>
              "\x1f/\x1f#{name}\x1f"
          end) ++ ["N #{length(processes)}"],
        "\n"
      ) <> "\n"

    ("MACUS1 #{byte_size(body)}\n" <> body)
    |> write(exec)
  end

  defp write(bytes, exec), do: send(exec.stdout, {:frame, {:binary, bytes}})

  defp names({:value, %{"processes" => processes}}), do: Enum.map(processes, & &1["name"])

  # Opens Incus and returns the subscription after the first snapshot.
  defp open(context, key \\ {"default", "c1"}) do
    {:ok, subscription} = subscribe(key)
    assert subscription.current == :pending
    connected(context.daemon)
    RuntimeEventsFixture.status(context.daemon, @open)
    exec = exec(elem(key, 1))
    snapshot(exec, [{1, "init"}, {50, "claude"}])
    {subscription, {:value, _} = entry} = next(subscription)
    assert names(entry) == ["init", "claude"]
    {subscription, exec}
  end

  # The running reader of the instance observer.
  defp reader do
    [pid] =
      for pid <- Task.Supervisor.children(Macus.Live.Tasks),
          {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
          match?({Source, _, _}, dictionary[:"$initial_call"]),
          do: pid

    pid
  end

  # Suspends a process for `ms`, as a stalled host would, if it still runs.
  defp stall(pid, ms) do
    suspended =
      try do
        :erlang.suspend_process(pid)
      catch
        :error, :badarg -> false
      end

    Process.sleep(ms)
    if suspended, do: :erlang.resume_process(pid)
  end

  defp signalled(exec) do
    operation = exec.operation
    assert_receive {:incus_control, ^operation, %{"command" => "signal", "signal" => 9}}, 3_000
    assert_receive {:incus_channel_closed, ^operation, "s1"}, 3_000
  end

  test "one exec of the fixed script, named only by its path, pushes snapshots", context do
    {:ok, subscription} = subscribe({"macus-containers", "docker-engine"})
    connected(context.daemon)
    RuntimeEventsFixture.status(context.daemon, @open)

    exec = exec("docker-engine")
    assert URI.decode_query(exec.qs)["project"] == "macus-containers"

    assert_receive {:incus_request_body, "POST", "/1.0/instances/docker-engine/exec", body}
    body = Jason.decode!(body)
    assert body["command"] == ["sh", "-c", Snapshot.script()]
    assert body["interactive"] == false
    refute Jason.encode!(body) =~ "docker-engine"
    refute Jason.encode!(body) =~ "macus-containers"

    snapshot(exec, [{1, "init"}, {77, "dockerd"}])
    {subscription, {:value, value}} = next(subscription)

    assert %{
             "process_count" => 2,
             "booted_at" => 1_700_000_000,
             "addresses" => [],
             "resources" => %{"cpus" => 1, "cpu_percent" => nil}
           } = value

    assert [%{"pid" => 1}, %{"pid" => 77, "args" => ["dockerd"], "cwd" => "/"}] =
             value["processes"]

    # An identical snapshot is not pushed; a changed one is, with the CPU
    # use since the last.
    snapshot(exec, [{1, "init"}, {77, "dockerd"}])
    quiet(subscription)
    snapshot(exec, [{1, "init"}, {77, "dockerd"}], "160 0 70 900 50")
    {subscription, {:value, value}} = next(subscription)
    assert value["resources"]["cpu_percent"] == 44.4
    quiet(subscription, 0)
  end

  test "snapshots split across frames, and several in one frame, are each read", context do
    {subscription, exec} = open(context)

    first = fn processes ->
      ref = make_ref()
      parent = self()

      # Capture what `snapshot/2` would write.
      fake = spawn(fn -> receive do: ({:frame, {:binary, b}} -> send(parent, {ref, b})) end)
      snapshot(%{exec | stdout: fake}, processes)
      receive do: ({^ref, bytes} -> bytes)
    end

    a = first.([{1, "init"}, {60, "codex"}])
    b = first.([{1, "init"}])
    {head, tail} = String.split_at(a, 10)
    write(head, exec)
    write(tail <> b, exec)

    {subscription, entry} = next(subscription)
    assert names(entry) == ["init", "codex"]
    {_subscription, entry} = next(subscription)
    assert names(entry) == ["init"]
  end

  test "two subscribers share one exec", context do
    {subscription, _exec} = open(context)
    {:ok, other} = subscribe()
    assert {:value, _} = other.current
    refute_receive {:incus, "POST", _, _, _}, 300
    Live.unsubscribe(other)
    quiet(subscription, 0)
  end

  test "the exec ends when the last subscriber leaves", context do
    {:ok, subscription} = subscribe({"default", "c1"}, grace: 100)
    connected(context.daemon)
    RuntimeEventsFixture.status(context.daemon, @open)
    exec = exec()
    snapshot(exec, [{1, "init"}])
    {subscription, {:value, _}} = next(subscription)

    Live.unsubscribe(subscription)
    signalled(exec)
    wait(fn -> Observers.whereis(Source, {"default", "c1"}) == nil end)
  end

  test "the exec ends when the observer is killed without terminating", context do
    {_subscription, exec} = open(context)
    observer = Observers.whereis(Source, {"default", "c1"})
    ref = Process.monitor(observer)
    Process.exit(observer, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    signalled(exec)
  end

  test "an upgrade that closes Incus while the runtime is ready ends the exec until it opens",
       context do
    {subscription, exec} = open(context)

    RuntimeEventsFixture.status(context.daemon, @upgrade_closed)
    {subscription, {:unavailable, "incus_closed"}} = next(subscription)
    signalled(exec)
    refute_receive {:incus, "POST", _, _, _}, 300

    RuntimeEventsFixture.status(context.daemon, @open)
    exec = exec()
    snapshot(exec, [{1, "init"}])
    {_subscription, entry} = next(subscription)
    assert names(entry) == ["init"]
  end

  test "the exec is renewed before its stream lifetime, staying available", context do
    Application.put_env(:macus, Source, settle_ms: 100, stream_ms: 2_000)
    {subscription, exec} = open(context)

    # Ended before the 2 s are over and replaced, with no unavailable between.
    signalled(exec)
    exec = exec()
    quiet(subscription, 0)
    snapshot(exec, [{1, "init"}, {90, "goose"}], "160 0 70 900 50")
    {_subscription, {:value, value}} = next(subscription)
    assert names({:value, value}) == ["init", "goose"]
    # The CPU counters carry over the renewal.
    assert value["resources"]["cpu_percent"] == 44.4
  end

  test "a reader stalled after its renewal was due has still signalled the exec", context do
    # A 2 s lifetime is renewed by 1 s. A host that stalls the reader from
    # 1.3 s until past the lifetime, when the control channel ends, finds the
    # exec signalled already: the margin is how late the reader may be.
    Application.put_env(:macus, Source, settle_ms: 100, stream_ms: 2_000)
    {:ok, subscription} = subscribe()
    connected(context.daemon)
    RuntimeEventsFixture.status(context.daemon, @open)
    exec = exec()
    started = System.monotonic_time(:millisecond)
    reader = reader()
    snapshot(exec, [{1, "init"}])
    {subscription, {:value, _}} = next(subscription)

    Process.sleep(max(1_300 - (System.monotonic_time(:millisecond) - started), 0))
    stall(reader, 900)

    signalled(exec)
    assert_receive {:incus, "POST", "/1.0/instances/c1/exec", _, _}
    quiet(subscription, 0)
  end

  test "an exec that ends just before the closing status is taken as closed, then retried",
       context do
    {subscription, exec} = open(context)

    send(exec.stdout, :close)
    {subscription, {:unavailable, "incus_closed"}} = next(subscription)

    # Incus is still open after the settle delay: a new exec, fresh data.
    exec = exec()
    snapshot(exec, [{1, "init"}, {80, "aider"}])
    {_subscription, entry} = next(subscription)
    assert names(entry) == ["init", "aider"]
  end

  test "a second failure while the instance runs is a failure that backs off", context do
    {subscription, exec} = open(context)
    send(exec.stdout, :close)
    {subscription, {:unavailable, "incus_closed"}} = next(subscription)

    exec = exec()
    send(exec.stdout, :close)
    {_subscription, {:unavailable, "exec_ended"}} = next(subscription)
  end

  test "an instance that is not running, or not listed, is unavailable and not exec'd", context do
    {:ok, stopped} = subscribe({"default", "off"})
    {:ok, missing} = subscribe({"default", "nope"})
    connected(context.daemon)
    RuntimeEventsFixture.status(context.daemon, @open)

    {_, {:unavailable, "not_running"}} = next(stopped)
    {_, {:unavailable, "not_found"}} = next(missing)
    refute_receive {:incus, "POST", _, _, _}, 300
  end

  test "an instance that stops ends its exec, and one that starts is exec'd", context do
    {subscription, exec} = open(context)
    assert_receive {:incus_ws, events, "/1.0/events"}

    Agent.update(context.backend, fn s ->
      put_in(s.instances[{"default", "c1"}]["status"], "Stopped")
    end)

    send(events, {:event, lifecycle("instance-stopped", "c1")})
    {subscription, {:unavailable, "not_running"}} = next(subscription)
    signalled(exec)

    Agent.update(context.backend, fn s ->
      put_in(s.instances[{"default", "c1"}]["status"], "Running")
    end)

    send(events, {:event, lifecycle("instance-started", "c1")})
    exec = exec()
    snapshot(exec, [{1, "init"}])
    {_subscription, entry} = next(subscription)
    assert names(entry) == ["init"]
  end

  test "an image without sh is unavailable and not retried", context do
    {:ok, subscription} = subscribe()
    connected(context.daemon)
    Agent.update(context.backend, &%{&1 | exit: 127})
    RuntimeEventsFixture.status(context.daemon, @open)
    exec = exec()
    write("", exec)
    send(exec.stdout, {:frame, {:text, ""}})

    {subscription, {:unavailable, "no_shell"}} = next(subscription)
    refute_receive {:incus, "POST", _, _, _}, 400
    quiet(subscription, 0)
  end

  test "a virtual machine whose agent does not answer is unavailable with that reason", context do
    Agent.update(
      context.backend,
      &%{&1 | exec: {:error, 500, "VM agent isn't currently running"}}
    )

    {:ok, subscription} = subscribe({"default", "vm1"})
    connected(context.daemon)
    RuntimeEventsFixture.status(context.daemon, @open)

    assert_receive {:incus, "POST", "/1.0/instances/vm1/exec", _, _}, 2_000
    {_subscription, {:unavailable, "agent_unavailable"}} = next(subscription)
  end

  test "malformed and oversized output are failures", context do
    {subscription, exec} = open(context)
    write("MACUS1 12\nnot a snapshot", exec)
    {subscription, {:unavailable, "snapshot_malformed"}} = next(subscription)
    signalled(exec)

    exec = exec()
    write("MACUS1 9999999\n", exec)
    {_subscription, {:unavailable, "snapshot_too_large"}} = next(subscription)
    signalled(exec)
  end

  test "joined while the runtime is not ready: unavailable, and nothing is exec'd", context do
    {:ok, subscription} = subscribe()
    connected(context.daemon)
    RuntimeEventsFixture.status(context.daemon, %{"state" => "starting", "phase" => "booting"})
    {_subscription, {:unavailable, "incus_closed"}} = next(subscription)
    refute_receive {:incus, "POST", _, _, _}, 300
  end

  test "at most eight instances are watched at once" do
    keys = for i <- 1..8, do: {"default", "w#{i}"}

    subscriptions =
      for key <- keys do
        {:ok, subscription} = subscribe(key, limit: Source.max_watched())
        subscription
      end

    assert {:error, :limit} = subscribe({"default", "w9"}, limit: Source.max_watched())
    # A key already watched still joins.
    assert {:ok, again} = subscribe({"default", "w1"}, limit: Source.max_watched())
    Live.unsubscribe(again)
    Enum.each(subscriptions, &Live.unsubscribe/1)
  end

  defp lifecycle(action, name) do
    %{
      "type" => "lifecycle",
      "timestamp" => "2026-12-07T00:00:00Z",
      "metadata" => %{"action" => action, "source" => "/1.0/instances/#{name}"},
      "project" => "default",
      "location" => "none"
    }
  end
end
