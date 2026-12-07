defmodule MacusWeb.InstanceChannelTest do
  # The instance channel over the instance observer, a fixture runtime.sock
  # and the Incus backend fixture. The observers and PubSub are global.
  use ExUnit.Case, async: false
  import Phoenix.ChannelTest

  @moduletag capture_log: true
  @endpoint MacusWeb.Endpoint

  alias Macus.Live.Observers
  alias Macus.MCP.IncusHost
  alias Macus.TestSupport.{AuthFixtures, DexFixtures, IncusBackend, RuntimeEventsFixture}

  @instances for i <- 1..9,
                 into: %{},
                 do:
                   {{"default", "c#{i}"},
                    %{
                      "name" => "c#{i}",
                      "project" => "default",
                      "type" => "container",
                      "status" => "Running",
                      "config" => %{}
                    }}

  @open %{"state" => "ready", "ready" => true, "phase" => "ready", "incus_access" => "open"}
  @closed %{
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

    Application.put_env(:macus, IncusHost,
      owner_uid: uid,
      owner_key: "owner-key",
      ready: {__MODULE__, :ready?, []}
    )

    on_exit(fn ->
      kill_observers()
      restore(IncusHost, host)
    end)

    {:ok, counter} = Agent.start_link(fn -> 0 end)

    IncusBackend.start!(Macus.Configuration.incus_socket(state), self(),
      extensions: ["instance_all_projects", "resources"],
      events: :quiet,
      script: &script(counter, &1)
    )

    daemon =
      start_supervised!({RuntimeEventsFixture, path: Macus.Configuration.runtime_socket(state)})

    %{daemon: daemon}
  end

  def ready?, do: true

  defp script(_counter, %{method: "GET", path: "/1.0/instances", qs: qs}) do
    if qs =~ "all-projects=true",
      do: {:sync, @instances |> Enum.sort() |> Enum.map(&elem(&1, 1))}
  end

  defp script(counter, %{method: "POST", path: "/1.0/instances/" <> _}) do
    n = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})
    id = "e2000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")

    {:async,
     %{
       "id" => id,
       "class" => "websocket",
       "description" => "Executing command",
       "created_at" => "2026-12-07T00:00:00Z",
       "updated_at" => "2026-12-07T00:00:00Z",
       "status" => "Running",
       "status_code" => 103,
       "resources" => %{},
       "metadata" => %{"fds" => %{"0" => "s0", "1" => "s1", "2" => "s2", "control" => "sc"}},
       "may_cancel" => false,
       "err" => "",
       "location" => "none"
     }}
  end

  defp script(_counter, _request), do: nil

  defp restore(key, {:ok, value}), do: Application.put_env(:macus, key, value)
  defp restore(key, :error), do: Application.delete_env(:macus, key)

  defp kill_observers do
    sources = [Macus.Live.Instance, Macus.Live.Instances, Macus.Live.Runtime]

    for source <- sources,
        pid <- Registry.select(Observers.Registry, [{{{source, :_}, :"$1", :_}, [], [:"$1"]}]) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  defp live(assigns),
    do: socket(MacusWeb.LiveSocket, nil, Map.merge(%{bearer: nil, certificate: nil}, assigns))

  @certificate %{fingerprint: String.duplicate("ab", 32), certificate: "der"}
  defp certified, do: live(%{certificate: @certificate})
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
  end

  defp stdout do
    assert_receive {:incus_channel_pid, _operation, "s1", stdout}, 2_000
    stdout
  end

  defp snapshot(stdout, names) do
    body =
      Enum.join(
        ["H 100 4096 900", "S btime 1700000000"] ++
          Enum.map(Enum.with_index(names, 10), fn {name, pid} ->
            "P #{pid} (#{name}) S 1 #{pid} #{pid} 0 -1 0 0 0 0 0 100 50 0 0 20 0 1 0 500 1000 64 0" <>
              "\x1f/\x1f#{name}\x1f"
          end) ++ ["N #{length(names)}"],
        "\n"
      ) <> "\n"

    send(stdout, {:frame, {:binary, "MACUS1 #{byte_size(body)}\n" <> body}})
  end

  test "a trusted certificate joins, is pushed snapshots, then unavailable while Incus is closed",
       context do
    {:ok, reply, _socket} = subscribe_and_join(certified(), "instance:default:c1", %{})
    assert reply == %{"v" => 1, "pending" => true}
    open(context)

    stdout = stdout()
    snapshot(stdout, ["init", "claude"])

    assert_push "snapshot", %{"v" => 1, "snapshot" => %{"processes" => processes}}
    assert Enum.map(processes, & &1["name"]) == ["init", "claude"]

    # A later join is given the current snapshot.
    {:ok, %{"v" => 1, "snapshot" => %{"processes" => ^processes}}, _} =
      subscribe_and_join(certified(), "instance:default:c1", %{})

    snapshot(stdout, ["init"])
    assert_push "snapshot", %{"snapshot" => %{"processes" => [%{"name" => "init"}]}}

    RuntimeEventsFixture.status(context.daemon, @closed)
    assert_push "unavailable", %{"v" => 1, "reason" => "incus_closed"}
  end

  test "the observer log names the certificate that started the exec and the observers it follows",
       context do
    level = Logger.level()
    Logger.configure(level: :info)
    live = Application.fetch_env(:macus, Macus.Live)
    # A short grace period, so the observer stops within the test.
    Application.put_env(:macus, Macus.Live, grace: 100)

    on_exit(fn ->
      Logger.configure(level: level)
      restore(Macus.Live, live)
    end)

    fingerprint = @certificate.fingerprint

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        {:ok, _, socket} = subscribe_and_join(certified(), "instance:default:c1", %{})
        open(context)
        snapshot(stdout(), ["init"])
        assert_push "snapshot", _

        observer = Observers.whereis(Macus.Live.Instance, {"default", "c1"})
        ref = Process.monitor(observer)
        Process.unlink(socket.channel_pid)
        leave(socket)
        assert_receive {:DOWN, ^ref, :process, _, :normal}, 2_000
      end)

    assert log =~ "Live observer started for instance:default:c1 by certificate #{fingerprint}"
    assert log =~ "Live observer started for instances by observer instance:default:c1"
    assert log =~ "Live observer started for runtime by observer instances"
    assert log =~ "Live observer for instance:default:c1 left by certificate #{fingerprint}"

    assert log =~
             "Live observer stopped for instance:default:c1, last subscribed by certificate #{fingerprint}"
  end

  test "a bearer alone or a docker certificate is refused with no exec", context do
    # The socket counts a docker-only certificate as none, so it holds only the bearer.
    assert {:error, %{reason: "unauthorized"}} =
             subscribe_and_join(
               live(%{bearer: bearer(["runtime.read"])}),
               "instance:default:c1",
               %{}
             )

    assert Observers.whereis(Macus.Live.Instance, {"default", "c1"}) == nil
    assert Observers.whereis(Macus.Live.Instances, :instances) == nil
    assert RuntimeEventsFixture.requests(context.daemon) == []
    refute_receive {:incus, _, _, _, _}, 100
  end

  test "an invalid topic is refused with nothing observed" do
    for topic <- ["instance:default", "instance:default:a/b", "instance::c1"] do
      assert {:error, %{reason: "invalid_topic"}} = subscribe_and_join(certified(), topic, %{})
    end

    assert Observers.count(Macus.Live.Instance) == 0
  end

  test "a ninth instance is refused and the eight watched continue" do
    sockets =
      for i <- 1..8 do
        {:ok, _, socket} = subscribe_and_join(certified(), "instance:default:c#{i}", %{})
        socket
      end

    assert {:error, %{reason: "watch_limit"}} =
             subscribe_and_join(certified(), "instance:default:c9", %{})

    assert Observers.count(Macus.Live.Instance) == 8
    assert Enum.all?(sockets, &Process.alive?(&1.channel_pid))
  end

  test "client events on the topic are refused", context do
    {:ok, _, socket} = subscribe_and_join(certified(), "instance:default:c1", %{})
    open(context)
    snapshot(stdout(), ["init"])
    assert_push "snapshot", _

    for event <- ["signal", "exec", "snapshot"] do
      ref = push(socket, event, %{"pid" => 1})
      assert_reply ref, :error, %{reason: "not_allowed"}
    end

    refute_receive {:incus_control, _, _}, 100
  end
end
