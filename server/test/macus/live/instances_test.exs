defmodule Macus.Live.InstancesTest do
  # The instances observer over a fixture runtime.sock (for incus_access)
  # and the Incus backend fixture. The observers, their registry and the
  # PubSub are global.
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias Macus.Live
  alias Macus.Live.{Observers, Subscription}
  alias Macus.Live.Instances, as: Source
  alias Macus.MCP.IncusHost
  alias Macus.TestSupport.{AuthFixtures, DexFixtures, IncusBackend, RuntimeEventsFixture}

  @instances %{
    {"default", "c1"} => %{
      "name" => "c1",
      "project" => "default",
      "type" => "container",
      "status" => "Running",
      "config" => %{"image.description" => "Alpine 3.22"}
    },
    {"default", "vm1"} => %{
      "name" => "vm1",
      "project" => "default",
      "type" => "virtual-machine",
      "status" => "Stopped",
      "config" => %{"image.os" => "Debian", "image.release" => "trixie"}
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

    {:ok, backend} = Agent.start_link(fn -> %{instances: @instances, fail: false, list_ms: 0} end)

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
    %{instances: instances, fail: fail, list_ms: list_ms} = Agent.get(backend, & &1)
    Process.sleep(list_ms)

    cond do
      fail -> {:error, 503, "Incus is closed to clients"}
      qs =~ "all-projects=true" -> {:sync, instances |> Enum.sort() |> Enum.map(&elem(&1, 1))}
      true -> nil
    end
  end

  defp script(backend, %{method: "GET", path: "/1.0/instances/" <> name, qs: qs}) do
    %{instances: instances, fail: fail} = Agent.get(backend, & &1)
    project = URI.decode_query(qs)["project"] || "default"

    cond do
      fail -> {:error, 503, "Incus is closed to clients"}
      instance = instances[{project, name}] -> {:sync, instance}
      true -> {:error, 404, "Instance not found"}
    end
  end

  defp script(_backend, _request), do: nil

  defp restore(key, {:ok, value}), do: Application.put_env(:macus, key, value)
  defp restore(key, :error), do: Application.delete_env(:macus, key)

  defp kill_observers do
    for {source, key} <- [{Source, :instances}, {Macus.Live.Runtime, :runtime}],
        pid = Observers.whereis(source, key) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  defp subscribe, do: Live.subscribe(Source, :instances, backoff: 50, max_backoff: 100)

  defp next(subscription) do
    receive do
      {Macus.Live, "instances", _, _, _} = message ->
        case Subscription.accept(subscription, message) do
          {:ok, subscription, entry} -> {subscription, entry}
          :ignore -> next(subscription)
        end
    after
      2_000 -> flunk("no entry")
    end
  end

  defp quiet(subscription, ms \\ 200) do
    receive do
      {Macus.Live, "instances", _, _, _} = message ->
        if match?({:ok, _, _}, Subscription.accept(subscription, message)),
          do: flunk("unexpected #{inspect(message)}"),
          else: quiet(subscription, ms)
    after
      ms -> :ok
    end
  end

  # The closing status has this long to come after what it explains.
  defp settle_slowly, do: Application.put_env(:macus, Source, settle_ms: 1_000)

  defp connected(daemon) do
    wait(fn -> RuntimeEventsFixture.streams(daemon) == 1 end)
    daemon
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

  defp flush_incus do
    receive do
      {:incus, _, _, _, _} -> flush_incus()
      {:incus_request_body, _, _, _} -> flush_incus()
      {:incus_ws, _, _} -> flush_incus()
      {:incus_ws_closed, _} -> flush_incus()
    after
      0 -> :ok
    end
  end

  defp events_socket do
    assert_receive {:incus_ws, ws, "/1.0/events"}, 2_000
    ws
  end

  defp lifecycle(action, source, extra \\ %{}) do
    %{
      "type" => "lifecycle",
      "timestamp" => "2026-12-07T00:00:00Z",
      "metadata" => Map.merge(%{"action" => action, "source" => source}, extra),
      "project" => URI.decode_query(URI.parse(source).query || "")["project"] || "default",
      "location" => "none"
    }
  end

  defp operation(status, instances, extra \\ %{}) do
    code = %{"Running" => 103, "Success" => 200, "Failure" => 400, "Cancelled" => 401}[status]

    %{
      "type" => "operation",
      "timestamp" => "2026-12-07T00:00:00Z",
      "metadata" => %{
        "id" => "39d824fa-e639-47fb-8e06-50626009161d",
        "class" => "task",
        "description" => "Creating instance",
        "status" => status,
        "status_code" => code,
        "resources" => %{"instances" => instances},
        "err" => if(code >= 400, do: "Failed creating instance from image", else: "")
      },
      "project" => "default",
      "location" => "none"
    }
    |> Map.merge(extra)
  end

  defp update(backend, fun), do: Agent.update(backend, &%{&1 | instances: fun.(&1.instances)})

  # Opens Incus and returns the subscription after the first list.
  defp open(context) do
    {:ok, subscription} = subscribe()
    assert subscription.current == :pending
    connected(context.daemon)
    RuntimeEventsFixture.status(context.daemon, @open)
    ws = events_socket()
    {subscription, {:value, instances}} = next(subscription)
    {subscription, ws, instances}
  end

  test "lists every project after subscribing to instance changes across them", context do
    {_subscription, _ws, instances} = open(context)

    assert instances == %{
             {"default", "c1"} => %{
               "project" => "default",
               "name" => "c1",
               "type" => "container",
               "status" => "Running",
               "image" => "Alpine 3.22"
             },
             {"default", "vm1"} => %{
               "project" => "default",
               "name" => "vm1",
               "type" => "virtual-machine",
               "status" => "Stopped",
               "image" => "Debian trixie"
             },
             {"macus-containers", "docker-engine"} => %{
               "project" => "macus-containers",
               "name" => "docker-engine",
               "type" => "container",
               "status" => "Running",
               "image" => nil
             }
           }

    # The subscription comes first, so no change between the two is missed.
    assert_received {:incus, "GET", "/1.0/events", events_qs, _}
    query = URI.decode_query(events_qs)
    assert query["all-projects"] == "true"
    assert query["type"] == "lifecycle,operation"
    assert_received {:incus, "GET", "/1.0/instances", list_qs, _}
    assert URI.decode_query(list_qs)["all-projects"] == "true"
  end

  test "a lifecycle event refetches only its instance, and a missing one is removed", context do
    {subscription, ws, _} = open(context)
    flush_incus()

    update(
      context.backend,
      &put_in(&1, [{"macus-containers", "docker-engine"}, "status"], "Stopped")
    )

    send(
      ws,
      {:event,
       lifecycle("instance-stopped", "/1.0/instances/docker-engine?project=macus-containers")}
    )

    {subscription, {:value, instances}} = next(subscription)
    assert instances[{"macus-containers", "docker-engine"}]["status"] == "Stopped"
    assert_receive {:incus, "GET", "/1.0/instances/docker-engine", qs, _}
    assert URI.decode_query(qs)["project"] == "macus-containers"
    refute_received {:incus, "GET", "/1.0/instances", _, _}

    # Deleted: the refetch finds nothing.
    update(context.backend, &Map.delete(&1, {"default", "vm1"}))
    send(ws, {:event, lifecycle("instance-deleted", "/1.0/instances/vm1")})
    {subscription, {:value, instances}} = next(subscription)
    refute Map.has_key?(instances, {"default", "vm1"})

    # Renamed: the new name is fetched and the old one removed.
    update(context.backend, fn instances ->
      {c1, instances} = Map.pop(instances, {"default", "c1"})
      Map.put(instances, {"default", "web"}, %{c1 | "name" => "web"})
    end)

    send(
      ws,
      {:event,
       lifecycle("instance-renamed", "/1.0/instances/web", %{"context" => %{"old_name" => "c1"}})}
    )

    {subscription, {:value, instances}} = next(subscription)

    assert Map.keys(instances) |> Enum.sort() ==
             [{"default", "web"}, {"macus-containers", "docker-engine"}]

    # Events about something else change nothing.
    send(ws, {:event, lifecycle("network-created", "/1.0/networks/n1")})
    quiet(subscription)
  end

  test "an instance whose create failed is removed, though Incus never says it was deleted",
       context do
    {subscription, ws, before} = open(context)
    flush_incus()

    # The events of a create that fails: Incus records the instance, then
    # removes it and fails the operation, with no `instance-deleted`.
    ghost = %{"name" => "ghost", "type" => "virtual-machine", "status" => "Stopped"}
    send(ws, {:event, operation("Running", ["/1.0/instances/ghost"])})
    update(context.backend, &Map.put(&1, {"default", "ghost"}, ghost))
    send(ws, {:event, lifecycle("instance-created", "/1.0/instances/ghost")})
    {subscription, {:value, instances}} = next(subscription)
    assert instances[{"default", "ghost"}]["status"] == "Stopped"

    update(context.backend, &Map.delete(&1, {"default", "ghost"}))
    send(ws, {:event, operation("Failure", ["/1.0/instances/ghost"])})
    {subscription, {:value, instances}} = next(subscription)
    assert instances == before

    # Only that instance was read, once for each event that changed it.
    assert_receive {:incus, "GET", "/1.0/instances/ghost", _, _}
    assert_receive {:incus, "GET", "/1.0/instances/ghost", _, _}
    refute_received {:incus, "GET", _, _, _}

    # Operations that go on or succeed read nothing.
    send(ws, {:event, operation("Running", ["/1.0/instances/c1"])})
    send(ws, {:event, operation("Success", ["/1.0/instances/c1"])})
    quiet(subscription)
    refute_received {:incus, "GET", _, _, _}
  end

  test "an upgrade that closes Incus while the runtime is ready makes the topic unavailable and reads nothing",
       context do
    {subscription, _ws, _} = open(context)
    flush_incus()

    RuntimeEventsFixture.status(context.daemon, @upgrade_closed)
    {subscription, entry} = next(subscription)
    assert entry == {:unavailable, "incus_closed"}
    # The subscription is ended and nothing is read or retried while closed.
    assert_receive {:incus_ws_closed, _}, 1_000
    update(context.backend, &put_in(&1, [{"default", "vm1"}, "status"], "Running"))
    refute_receive {:incus, _, _, _, _}, 400
    quiet(subscription, 0)

    # Open again: a fresh subscription and list.
    RuntimeEventsFixture.status(context.daemon, @open)
    _ws = events_socket()
    {_subscription, {:value, instances}} = next(subscription)
    assert instances[{"default", "vm1"}]["status"] == "Running"
  end

  test "a broken stream just before the closing status is taken as closed, not backed off from",
       context do
    settle_slowly()
    {subscription, ws, _} = open(context)
    observer = Observers.whereis(Source, :instances)
    flush_incus()

    # The daemon ends open client streams as it closes access.
    send(ws, :close)
    {subscription, entry} = next(subscription)
    assert entry == {:unavailable, "incus_closed"}
    RuntimeEventsFixture.status(context.daemon, @upgrade_closed)

    # Past the settle delay: no retry while closed.
    refute_receive {:incus, _, _, _, _}, 1_300
    quiet(subscription, 0)

    RuntimeEventsFixture.status(context.daemon, @open)
    _ws = events_socket()
    {_subscription, {:value, _}} = next(subscription)
    assert Observers.whereis(Source, :instances) == observer
  end

  test "a refused read just before the closing status is taken as closed, not backed off from",
       context do
    settle_slowly()
    {subscription, ws, _} = open(context)
    flush_incus()

    Agent.update(context.backend, &%{&1 | fail: true})
    send(ws, {:event, lifecycle("instance-started", "/1.0/instances/c1")})
    {subscription, entry} = next(subscription)
    assert entry == {:unavailable, "incus_closed"}
    RuntimeEventsFixture.status(context.daemon, @upgrade_closed)
    flush_incus()
    refute_receive {:incus, _, _, _, _}, 1_300
    quiet(subscription, 0)

    Agent.update(context.backend, &%{&1 | fail: false})
    RuntimeEventsFixture.status(context.daemon, @open)
    _ws = events_socket()
    {_subscription, {:value, _}} = next(subscription)
  end

  test "a subscription that ends while Incus stays open recovers with fresh data", context do
    {subscription, ws, _} = open(context)
    update(context.backend, &put_in(&1, [{"default", "c1"}, "status"], "Frozen"))
    send(ws, :close)
    {subscription, {:unavailable, "incus_closed"}} = next(subscription)

    # Access stays open, so after the settle delay it subscribes and lists again.
    _ws = events_socket()
    {_subscription, {:value, instances}} = next(subscription)
    assert instances[{"default", "c1"}]["status"] == "Frozen"
  end

  test "a second failure while Incus stays open is a failure that backs off", context do
    {subscription, ws, _} = open(context)
    Agent.update(context.backend, &%{&1 | fail: true})
    send(ws, :close)
    {subscription, {:unavailable, "incus_closed"}} = next(subscription)
    {subscription, {:unavailable, "incus_unreachable"}} = next(subscription)

    # The observer restarts the source, which lists again once Incus answers.
    Agent.update(context.backend, &%{&1 | fail: false})
    {_subscription, {:value, _}} = next(subscription)
  end

  test "the subscription is renewed before its stream lifetime, staying available", context do
    Application.put_env(:macus, Source, settle_ms: 100, stream_ms: 2_000)
    {subscription, _ws, _} = open(context)
    update(context.backend, &put_in(&1, [{"default", "vm1"}, "status"], "Running"))

    # A new subscription and list, with no unavailable between.
    _ws = events_socket()
    {_subscription, entry} = next(subscription)
    assert {:value, %{{"default", "vm1"} => %{"status" => "Running"}}} = entry
  end

  test "a slow list does not carry the renewal past the stream lifetime", context do
    # Each list takes 1,100 ms of the 2 s lifetime, longer than the renewal
    # margin: the renewal counts from when the subscription opened, not from
    # when its list ended, so it comes as the list ends rather than after
    # the stream has.
    Application.put_env(:macus, Source, settle_ms: 100, stream_ms: 2_000)
    Agent.update(context.backend, &%{&1 | list_ms: 1_100})
    {subscription, _ws, _} = open(context)
    update(context.backend, &put_in(&1, [{"default", "vm1"}, "status"], "Running"))

    _ws = events_socket()
    {_subscription, entry} = next(subscription)
    assert {:value, %{{"default", "vm1"} => %{"status" => "Running"}}} = entry
  end

  test "joined while the runtime is not ready: unavailable, and nothing is read", context do
    {:ok, subscription} = subscribe()
    connected(context.daemon)
    RuntimeEventsFixture.status(context.daemon, %{"state" => "starting", "phase" => "booting"})
    {subscription, {:unavailable, "incus_closed"}} = next(subscription)
    refute_receive {:incus, _, _, _, _}, 200

    # A later subscriber is given the same.
    {:ok, other} = Live.subscribe(Source, :instances)
    assert other.current == {:unavailable, "incus_closed"}
    Live.unsubscribe(other)
    quiet(subscription, 0)
  end

  test "the runtime stream ending closes access", context do
    {subscription, _ws, _} = open(context)
    RuntimeEventsFixture.drop(context.daemon)
    {_subscription, {:unavailable, "incus_closed"}} = next(subscription)
    assert_receive {:incus_ws_closed, _}, 1_000
  end

  test "a runtime observer restarted and opened by another subscriber first is followed",
       context do
    {subscription, _ws, _} = open(context)
    observer = Observers.whereis(Source, :instances)

    # The instances observer sees the runtime observer's exit only after
    # another subscriber has started a new one and it has read `open`.
    :sys.suspend(observer)
    runtime_pid = Observers.whereis(Macus.Live.Runtime, :runtime)
    ref = Process.monitor(runtime_pid)
    Process.exit(runtime_pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    wait(fn -> RuntimeEventsFixture.streams(context.daemon) == 0 end)

    {:ok, runtime} = Live.subscribe(Macus.Live.Runtime, :runtime)
    connected(context.daemon)
    RuntimeEventsFixture.status(context.daemon, @open)
    observer_pid = runtime.observer

    # Its last broadcast: open, with its own Incus reads finished.
    assert_receive {Macus.Live, _, ^observer_pid, _,
                    {:value,
                     %{"status" => %{"incus_access" => "open"}, "incus" => %{"state" => "open"}}}},
                   2_000

    flush_incus()
    :sys.resume(observer)

    # Unavailable while it lists afresh under the new observer, then current.
    {subscription, {:unavailable, "incus_closed"}} = next(subscription)
    _ws = events_socket()
    {_subscription, {:value, _}} = next(subscription)
    Live.unsubscribe(runtime)
  end

  test "the reader ends its subscription when the observer is killed without terminating",
       context do
    {_subscription, _ws, _} = open(context)
    observer = Observers.whereis(Source, :instances)
    ref = Process.monitor(observer)
    Process.exit(observer, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert_receive {:incus_ws_closed, _}, 2_000
  end

  describe "keys/1" do
    test "names the instance an event is about, its project and a renamed one's old name" do
      assert Source.keys(lifecycle("instance-started", "/1.0/instances/c1")) == [
               {"default", "c1"}
             ]

      assert Source.keys(lifecycle("instance-started", "/1.0/instances/a%20b?project=p")) ==
               [{"p", "a b"}]

      assert Source.keys(lifecycle("instance-snapshot-created", "/1.0/instances/c1/snapshots/s")) ==
               [{"default", "c1"}]

      assert Source.keys(
               lifecycle("instance-renamed", "/1.0/instances/new", %{
                 "context" => %{"old_name" => "old"}
               })
             ) == [{"default", "new"}, {"default", "old"}]
    end

    test "names the instances of an operation that failed or was cancelled" do
      assert Source.keys(operation("Failure", ["/1.0/instances/ghost"])) ==
               [{"default", "ghost"}]

      assert Source.keys(
               operation("Cancelled", ["/1.0/instances/a?project=p", "/1.0/instances/b"], %{
                 "project" => "p"
               })
             ) == [{"p", "a"}, {"p", "b"}]

      assert Source.keys(operation("Running", ["/1.0/instances/ghost"])) == []
      assert Source.keys(operation("Success", ["/1.0/instances/ghost"])) == []
      assert Source.keys(operation("Failure", ["/1.0/images/x", 7])) == []
      assert Source.keys(operation("Failure", nil)) == []
      assert Source.keys(%{"type" => "operation", "metadata" => %{"status_code" => 400}}) == []
    end

    test "ignores other events and malformed sources" do
      assert Source.keys(lifecycle("network-created", "/1.0/networks/n1")) == []
      assert Source.keys(lifecycle("instance-started", "/1.0/networks/n1")) == []
      assert Source.keys(lifecycle("instance-started", "/1.0/instances/")) == []
      assert Source.keys(%{"type" => "logging", "metadata" => %{}}) == []

      assert Source.keys(%{
               "type" => "lifecycle",
               "metadata" => %{"action" => "instance-started"}
             }) == []
    end
  end
end
