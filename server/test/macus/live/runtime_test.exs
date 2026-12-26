defmodule Macus.Live.RuntimeTest do
  # The runtime observer over a fixture runtime.sock and the Incus backend
  # fixture. The observer, its registry and the PubSub are global.
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias Macus.Live
  alias Macus.Live.{Observers, Subscription}
  alias Macus.Live.Runtime, as: Source
  alias Macus.MCP.IncusHost
  alias Macus.TestSupport.{AuthFixtures, DexFixtures, IncusBackend, RuntimeEventsFixture}

  @resources %{
    "cpu" => %{"architecture" => "aarch64", "total" => 4, "sockets" => []},
    "memory" => %{
      "total" => 8_589_934_592,
      "used" => 1_073_741_824,
      "nodes" => [],
      "hugepages_total" => 0,
      "hugepages_used" => 0,
      "hugepages_size" => 0
    },
    "storage" => %{
      "total" => 2,
      "disks" => [%{"id" => "vda", "size" => 68_719_476_736}, %{"id" => "vdb", "size" => 1024}]
    }
  }

  setup do
    kill_observer()
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state_dir, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(state_dir, uid)
    {:ok, state} = Macus.Configuration.new(state_dir)

    host = Application.fetch_env(:macus, IncusHost)
    runtime = Application.fetch_env(:macus, Source)

    Application.put_env(:macus, IncusHost,
      owner_uid: uid,
      owner_key: "owner-key",
      ready: {__MODULE__, :ready?, []}
    )

    on_exit(fn ->
      kill_observer()
      restore(IncusHost, host)
      restore(Source, runtime)
    end)

    {:ok, resources} = Agent.start_link(fn -> {:sync, @resources} end)
    # How long GET /1.0 takes, in ms.
    {:ok, delay} = Agent.start_link(fn -> 0 end)

    IncusBackend.start!(Macus.Configuration.incus_socket(state), self(),
      extensions: ["resources"],
      script: fn
        %{path: "/1.0/resources"} ->
          Agent.get(resources, & &1)

        %{path: "/1.0"} ->
          Process.sleep(Agent.get(delay, & &1))
          nil

        _ ->
          nil
      end
    )

    Phoenix.PubSub.subscribe(Macus.PubSub, Source.access_topic())
    %{sock: Macus.Configuration.runtime_socket(state), resources: resources, delay: delay}
  end

  def ready?, do: true

  defp restore(key, {:ok, value}), do: Application.put_env(:macus, key, value)
  defp restore(key, :error), do: Application.delete_env(:macus, key)

  defp kill_observer do
    if pid = Observers.whereis(Source, :runtime) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  defp daemon(context, opts \\ []),
    do: start_supervised!({RuntimeEventsFixture, [path: context.sock] ++ opts})

  defp subscribe, do: Live.subscribe(Source, :runtime, backoff: 50, max_backoff: 100)

  # Only the observer's broadcasts: access changes and Incus requests stay
  # in the mailbox for their own assertions.
  defp next(subscription) do
    receive do
      {Macus.Live, _, _, _, _} = message ->
        case Subscription.accept(subscription, message) do
          {:ok, subscription, entry} -> {subscription, entry}
          :ignore -> next(subscription)
        end
    after
      2_000 -> flunk("no entry")
    end
  end

  defp quiet(subscription, ms \\ 150) do
    receive do
      {Macus.Live, _, _, _, _} = message ->
        if match?({:ok, _, _}, Subscription.accept(subscription, message)),
          do: flunk("unexpected #{inspect(message)}"),
          else: quiet(subscription, ms)
    after
      ms -> :ok
    end
  end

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

  defp status(daemon, fields), do: RuntimeEventsFixture.status(daemon, fields)

  @ready %{"state" => "ready", "ready" => true, "phase" => "ready", "incus_access" => "open"}

  defp figures do
    %{
      "state" => "open",
      "version" => %{"value" => "7.0"},
      "resources" => %{
        "value" => %{
          "cpus" => 4,
          "memory" => %{"total" => 8_589_934_592, "used" => 1_073_741_824},
          "disk" => %{"total" => 68_719_477_760}
        }
      }
    }
  end

  defp refute_incus_read, do: refute_received({:incus, _, "/1.0" <> _, _, _})

  # One read of the figures: the version from GET /1.0, then the resources.
  defp assert_incus_read do
    assert_receive {:incus, "GET", "/1.0", _, _}
    assert_receive {:incus, "GET", "/1.0/resources", _, _}
  end

  test "statuses are pushed as they arrive, and Incus is read once each time it opens",
       context do
    daemon = daemon(context)
    {:ok, subscription} = subscribe()
    assert subscription.current == :pending
    connected(daemon)

    status(daemon, %{})
    {subscription, {:value, %{"status" => stopped, "incus" => incus}}} = next(subscription)
    assert stopped["state"] == "stopped"
    assert incus == %{"state" => "closed"}
    assert_receive {Source, :incus_access, "closed"}

    status(daemon, %{"state" => "starting", "phase" => "booting", "operation" => "start"})
    {subscription, {:value, %{"status" => %{"phase" => "booting"}}}} = next(subscription)
    quiet(subscription)
    refute_incus_read()

    status(daemon, @ready)

    {subscription, {:value, %{"status" => ready, "incus" => %{"state" => "reading"}}}} =
      next(subscription)

    assert ready["incus_access"] == "open"
    assert_receive {Source, :incus_access, "open"}
    {subscription, {:value, %{"status" => ^ready, "incus" => incus}}} = next(subscription)
    assert incus == figures()
    assert_incus_read()

    # A keep-alive, and the same access again, read nothing more.
    RuntimeEventsFixture.keep_alive(daemon)
    status(daemon, Map.put(@ready, "elapsed_seconds", 9))
    {subscription, {:value, %{"incus" => ^incus}}} = next(subscription)
    quiet(subscription)
    refute_incus_read()

    # A new subscriber is given the whole current value.
    task = Task.async(fn -> subscribe() end)
    assert {:ok, %{current: {:value, %{"incus" => ^incus}}}} = Task.await(task)
  end

  test "an upgrade closes Incus while ready and its figures return only after it ends; " <>
         "then a rollback",
       context do
    daemon = daemon(context)
    {:ok, subscription} = subscribe()
    connected(daemon)
    status(daemon, @ready)
    {subscription, {:value, %{"incus" => %{"state" => "reading"}}}} = next(subscription)
    {subscription, {:value, %{"incus" => %{"state" => "open"}}}} = next(subscription)
    assert_incus_read()

    upgrade = [
      Map.put(@ready, "operation", "upgrade"),
      Map.merge(@ready, %{"operation" => "upgrade", "incus_access" => "closed"}),
      Map.merge(@ready, %{
        "operation" => "upgrade",
        "phase" => "reading_inventory",
        "incus_access" => "closed"
      }),
      %{"state" => "ready", "operation" => "upgrade", "phase" => "stopping"},
      %{"state" => "stopping", "operation" => "upgrade", "phase" => "stopping"},
      %{"state" => "starting", "operation" => "upgrade", "phase" => "booting"},
      %{"state" => "starting", "operation" => "upgrade", "phase" => "verifying"}
    ]

    subscription =
      Enum.reduce(upgrade, subscription, fn line, subscription ->
        status(daemon, line)
        {subscription, {:value, %{"status" => status, "incus" => incus}}} = next(subscription)
        assert status["phase"] == line["phase"]
        assert status["operation"] == "upgrade"
        # Open only for the staging checks.
        if status["incus_access"] == "open",
          do: assert(incus["state"] == "open"),
          else: assert(incus == %{"state" => "closed"})

        quiet(subscription, 50)
        subscription
      end)

    assert_receive {Source, :incus_access, "closed"}
    refute_incus_read()

    status(daemon, @ready)

    {subscription, {:value, %{"status" => ended, "incus" => %{"state" => "reading"}}}} =
      next(subscription)

    refute Map.has_key?(ended, "operation")
    {subscription, {:value, %{"incus" => incus}}} = next(subscription)
    assert incus == figures()
    assert_receive {Source, :incus_access, "open"}
    assert_incus_read()

    rollback = [
      Map.put(@ready, "operation", "rollback"),
      %{"state" => "ready", "operation" => "rollback", "phase" => "stopping"},
      %{"state" => "stopping", "operation" => "rollback", "phase" => "stopping"},
      %{"state" => "stopped"}
    ]

    Enum.reduce(rollback, subscription, fn line, subscription ->
      status(daemon, line)
      {subscription, {:value, %{"status" => status}}} = next(subscription)
      assert status["state"] == line["state"]
      assert status["operation"] == line["operation"]
      quiet(subscription, 50)
      subscription
    end)

    refute_incus_read()
  end

  test "lines that arrive together are each pushed, in order", context do
    daemon = daemon(context)
    {:ok, subscription} = subscribe()
    connected(daemon)

    lines = [
      %{"state" => "starting", "phase" => "booting", "operation" => "start"},
      %{"state" => "starting", "phase" => "verifying", "operation" => "start"},
      @ready
    ]

    RuntimeEventsFixture.raw(
      daemon,
      Enum.map_join(lines, &(Jason.encode!(RuntimeEventsFixture.line(&1)) <> "\n"))
    )

    {subscription, {:value, %{"status" => %{"phase" => "booting"}}}} = next(subscription)
    {subscription, {:value, %{"status" => %{"phase" => "verifying"}}}} = next(subscription)

    {subscription, {:value, %{"status" => %{"phase" => "ready"}, "incus" => reading}}} =
      next(subscription)

    assert reading == %{"state" => "reading"}
    {_subscription, {:value, %{"incus" => incus}}} = next(subscription)
    assert incus == figures()
  end

  test "a read still running when access closes, or when the stream ends, is cancelled",
       context do
    Agent.update(context.delay, fn _ -> 300 end)
    daemon = daemon(context)
    {:ok, subscription} = subscribe()
    connected(daemon)

    status(daemon, @ready)
    {subscription, {:value, %{"incus" => %{"state" => "reading"}}}} = next(subscription)
    assert_receive {:incus_request_body, "GET", "/1.0", _}
    status(daemon, Map.put(@ready, "incus_access", "closed"))
    {subscription, {:value, %{"incus" => %{"state" => "closed"}}}} = next(subscription)
    quiet(subscription, 600)
    refute_received {:incus_request_body, _, "/1.0/resources", _}

    status(daemon, @ready)
    {subscription, {:value, %{"incus" => %{"state" => "reading"}}}} = next(subscription)
    assert_receive {:incus_request_body, "GET", "/1.0", _}
    RuntimeEventsFixture.drop(daemon)
    {subscription, {:unavailable, "runtime_stream_closed"}} = next(subscription)
    quiet(subscription, 600)
    refute_received {:incus_request_body, _, "/1.0/resources", _}
  end

  test "a failed Incus read is unavailable for that figure only", context do
    Agent.update(context.resources, fn _ -> {:error, 500, "boom"} end)
    daemon = daemon(context)
    {:ok, subscription} = subscribe()
    connected(daemon)
    status(daemon, @ready)
    {subscription, {:value, %{"incus" => %{"state" => "reading"}}}} = next(subscription)
    {_subscription, {:value, %{"incus" => incus}}} = next(subscription)
    assert incus["version"] == %{"value" => "7.0"}
    assert incus["resources"] == %{"unavailable" => "incus_read_failed"}
  end

  test "without runtime.sock the topic is unavailable, and it connects once the daemon serves",
       context do
    {:ok, subscription} = subscribe()
    assert subscription.current == {:unavailable, "runtime_unavailable"}
    daemon = connected(daemon(context))
    status(daemon, %{"state" => "stopped"})
    {_subscription, {:value, %{"status" => %{"state" => "stopped"}}}} = next(subscription)
  end

  test "a daemon restart is unavailable at once, closes access, and resumes with a fresh status",
       context do
    daemon = daemon(context)
    {:ok, subscription} = subscribe()
    connected(daemon)
    status(daemon, @ready)
    {subscription, {:value, _}} = next(subscription)
    {subscription, {:value, %{"incus" => %{"state" => "open"}}}} = next(subscription)
    assert_receive {Source, :incus_access, "open"}

    RuntimeEventsFixture.drop(daemon)
    {subscription, {:unavailable, "runtime_stream_closed"}} = next(subscription)
    assert_receive {Source, :incus_access, "closed"}

    # The observer reconnects after its backoff; the restarted daemon sends
    # its status first.
    connected(daemon)
    status(daemon, %{"state" => "stopped"})

    {_subscription, {:value, %{"status" => %{"state" => "stopped"}, "incus" => incus}}} =
      next(subscription)

    assert incus == %{"state" => "closed"}
  end

  test "keep-alives hold a stream open, and without them it stalls", context do
    # The observer's clock is moved instead of waited for, so a slow machine
    # cannot use up the limit between two keep-alives.
    Application.put_env(:macus, Source, stall_ms: 60_000)
    daemon = daemon(context)
    {:ok, subscription} = subscribe()
    connected(daemon)
    status(daemon, %{})
    {subscription, {:value, _}} = next(subscription)
    observer = Observers.whereis(Source, :runtime)

    # Together far past the limit, each time within it.
    for _ <- 1..4 do
      aged = age(observer, 40_000)
      RuntimeEventsFixture.keep_alive(daemon)
      wait(fn -> seen(observer) > aged end)
      send(observer, :stall_check)
    end

    # Handled after every check above.
    seen(observer)
    quiet(subscription, 0)

    age(observer, 60_001)
    send(observer, :stall_check)
    {_subscription, {:unavailable, "runtime_stream_stalled"}} = next(subscription)
  end

  test "a silent stream is found by the source's own checks", context do
    Application.put_env(:macus, Source, stall_ms: 300)
    daemon(context)
    {:ok, subscription} = subscribe()
    {_subscription, {:unavailable, "runtime_stream_stalled"}} = next(subscription)
  end

  # When the observer last heard from the stream, on its own clock.
  defp seen(observer), do: :sys.get_state(observer).source_state.seen

  # Lets `ms` pass for the stream; returns when it was then last heard.
  defp age(observer, ms) do
    :sys.replace_state(observer, fn %{source_state: source} = state ->
      %{state | source_state: %{source | seen: source.seen - ms}}
    end).source_state.seen
  end
end
