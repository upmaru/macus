defmodule MacusWeb.InstancesChannelTest do
  # The instances channel over the instances observer, a fixture
  # runtime.sock and the Incus backend fixture. The observers and PubSub
  # are global.
  use ExUnit.Case, async: false
  import Phoenix.ChannelTest

  @moduletag capture_log: true
  @endpoint MacusWeb.Endpoint

  alias Macus.Live.Observers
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
    {"macus-containers", "docker-engine"} => %{
      "name" => "docker-engine",
      "project" => "macus-containers",
      "type" => "container",
      "status" => "Running",
      "config" => %{}
    }
  }

  @open %{"state" => "ready", "ready" => true, "phase" => "ready", "incus_access" => "open"}

  # Every push waits on observer work in other processes: the runtime line,
  # the instances observer's Incus subscription, list or refetch, and
  # PubSub. ExUnit's 100 ms default is shorter than that under load, so
  # each push gets this bound instead.
  @push 2_000

  setup do
    kill_observers()
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state_dir, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(state_dir, uid)
    {:ok, state} = Macus.Configuration.new(state_dir)
    host = Application.fetch_env(:macus, IncusHost)

    Application.put_env(:macus, IncusHost,
      owner_uid: uid,
      owner_key: "owner-key",
      ready: {__MODULE__, :ready?, []}
    )

    on_exit(fn ->
      kill_observers()
      restore(IncusHost, host)
    end)

    {:ok, backend} = Agent.start_link(fn -> @instances end)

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
      do: {:sync, Agent.get(backend, & &1) |> Enum.sort() |> Enum.map(&elem(&1, 1))}
  end

  defp script(backend, %{method: "GET", path: "/1.0/instances/" <> name, qs: qs}) do
    project = URI.decode_query(qs)["project"] || "default"

    case Agent.get(backend, &Map.get(&1, {project, name})) do
      nil -> {:error, 404, "Instance not found"}
      instance -> {:sync, instance}
    end
  end

  defp script(_backend, _request), do: nil

  defp restore(key, {:ok, value}), do: Application.put_env(:macus, key, value)
  defp restore(key, :error), do: Application.delete_env(:macus, key)

  defp kill_observers do
    for {source, key} <- [{Macus.Live.Instances, :instances}, {Macus.Live.Runtime, :runtime}],
        pid = Observers.whereis(source, key) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  defp live(assigns),
    do: socket(MacusWeb.LiveSocket, nil, Map.merge(%{bearer: nil, certificate: nil}, assigns))

  @certificate %{fingerprint: String.duplicate("ab", 32), certificate: "der"}
  defp bearer(scopes), do: %{principal: "owner", owner_key: "k", scopes: scopes}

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

  defp open(context) do
    wait(fn -> RuntimeEventsFixture.streams(context.daemon) == 1 end)
    RuntimeEventsFixture.status(context.daemon, @open)
    assert_receive {:incus_ws, ws, "/1.0/events"}, 2_000
    ws
  end

  defp lifecycle(action, name, project \\ "default") do
    %{
      "type" => "lifecycle",
      "timestamp" => "2026-12-07T00:00:00Z",
      "metadata" => %{"action" => action, "source" => "/1.0/instances/#{name}?project=#{project}"},
      "project" => project,
      "location" => "none"
    }
  end

  test "a trusted certificate joins and is pushed the list, then upserts and removes", context do
    {:ok, reply, _socket} =
      subscribe_and_join(live(%{certificate: @certificate}), "instances", %{})

    assert reply == %{"v" => 1, "pending" => true}
    ws = open(context)

    # The first list replaces whatever the client held.
    assert_push "upsert", %{"v" => 1, "complete" => true, "instances" => instances}, @push

    assert instances == [
             %{
               "project" => "default",
               "name" => "c1",
               "type" => "container",
               "status" => "Running",
               "image" => "Alpine 3.22"
             },
             %{
               "project" => "macus-containers",
               "name" => "docker-engine",
               "type" => "container",
               "status" => "Running",
               "image" => nil
             }
           ]

    # A later join is given the whole list across projects.
    {:ok, %{"v" => 1, "instances" => ^instances}, _} =
      subscribe_and_join(live(%{certificate: @certificate}), "instances", %{})

    # An instance started elsewhere: only it is pushed.
    Agent.update(context.backend, fn instances ->
      Map.put(instances, {"default", "c2"}, %{
        "name" => "c2",
        "project" => "default",
        "type" => "virtual-machine",
        "status" => "Running",
        "config" => %{}
      })
    end)

    send(ws, {:event, lifecycle("instance-started", "c2")})

    assert_push "upsert",
                %{"v" => 1, "instances" => [%{"name" => "c2", "status" => "Running"}]} = push,
                @push

    refute Map.has_key?(push, "complete")

    # Deleted elsewhere: removed.
    Agent.update(context.backend, &Map.delete(&1, {"macus-containers", "docker-engine"}))
    send(ws, {:event, lifecycle("instance-deleted", "docker-engine", "macus-containers")})

    assert_push "remove",
                %{
                  "v" => 1,
                  "instances" => [%{"project" => "macus-containers", "name" => "docker-engine"}]
                },
                @push
  end

  test "unavailable while Incus is closed, then the whole list again", context do
    {:ok, _, _socket} = subscribe_and_join(live(%{certificate: @certificate}), "instances", %{})
    open(context)
    assert_push "upsert", %{"complete" => true}, @push

    RuntimeEventsFixture.status(context.daemon, %{
      "state" => "ready",
      "ready" => true,
      "operation" => "upgrade",
      "phase" => "reading_inventory",
      "incus_access" => "closed"
    })

    assert_push "unavailable", %{"v" => 1, "reason" => "incus_closed"}, @push

    # Removed while closed: the next list replaces the client's.
    Agent.update(context.backend, &Map.delete(&1, {"default", "c1"}))
    RuntimeEventsFixture.status(context.daemon, @open)

    assert_push "upsert",
                %{"complete" => true, "instances" => [%{"name" => "docker-engine"}]},
                @push
  end

  test "a bearer alone or a docker certificate is refused with no Incus request", context do
    # The socket counts a docker-only certificate as none, so it holds only the bearer.
    for assigns <- [%{bearer: bearer(["runtime.read", "runtime.write"])}] do
      assert {:error, %{reason: "unauthorized"}} =
               subscribe_and_join(live(assigns), "instances", %{})
    end

    assert Observers.whereis(Macus.Live.Instances, :instances) == nil
    assert Observers.whereis(Macus.Live.Runtime, :runtime) == nil
    assert RuntimeEventsFixture.requests(context.daemon) == []
    refute_receive {:incus, _, _, _, _}, 100
  end

  test "client events on the topic are refused", context do
    {:ok, _, socket} = subscribe_and_join(live(%{certificate: @certificate}), "instances", %{})
    open(context)
    assert_push "upsert", %{"complete" => true}, @push

    for event <- ["upsert", "remove", "exec"] do
      ref = push(socket, event, %{"name" => "c1"})
      assert_reply ref, :error, %{reason: "not_allowed"}
    end

    refute_receive {:incus, "POST", _, _, _}, 100
  end
end
