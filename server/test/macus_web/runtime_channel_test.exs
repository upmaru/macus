defmodule MacusWeb.RuntimeChannelTest do
  # The runtime channel over the runtime observer and a fixture runtime.sock.
  # The observer and PubSub are global.
  use ExUnit.Case, async: false
  import Phoenix.ChannelTest

  @moduletag capture_log: true
  @endpoint MacusWeb.Endpoint

  alias Macus.Live.Observers
  alias Macus.TestSupport.{AuthFixtures, DexFixtures, RuntimeEventsFixture}

  setup do
    kill_observer()
    on_exit(&kill_observer/0)
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state_dir, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(state_dir, uid)
    {:ok, state} = Macus.Configuration.new(state_dir)

    daemon =
      start_supervised!({RuntimeEventsFixture, path: Macus.Configuration.runtime_socket(state)})

    %{daemon: daemon}
  end

  defp kill_observer do
    if pid = Observers.whereis(Macus.Live.Runtime, :runtime) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  defp live(assigns),
    do: socket(MacusWeb.LiveSocket, nil, Map.merge(%{bearer: nil, certificate: nil}, assigns))

  defp bearer(scopes), do: %{principal: "owner", owner_key: "k", scopes: scopes}
  @certificate %{fingerprint: String.duplicate("ab", 32), certificate: "der"}

  defp connected(daemon), do: wait(fn -> RuntimeEventsFixture.streams(daemon) == 1 end)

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

  test "a bearer with runtime.read joins and gets a push per status line", context do
    {:ok, reply, _socket} =
      subscribe_and_join(live(%{bearer: bearer(["runtime.read"])}), "runtime", %{})

    assert reply == %{"v" => 1, "pending" => true}
    connected(context.daemon)

    lines = [
      %{"state" => "stopped"},
      %{"state" => "starting", "operation" => "start", "phase" => "booting"},
      %{"state" => "starting", "operation" => "start", "phase" => "verifying"},
      %{"state" => "ready", "ready" => true, "operation" => "start", "phase" => "ready"},
      %{"state" => "failed", "last_error" => "Guest exited unexpectedly"}
    ]

    for line <- lines do
      RuntimeEventsFixture.status(context.daemon, line)
      assert_push "status", %{"v" => 1, "status" => status, "incus" => %{"state" => "closed"}}
      assert status["state"] == line["state"]
      assert status["phase"] == line["phase"]
      assert status["last_error"] == line["last_error"]
    end

    # A keep-alive pushes nothing.
    RuntimeEventsFixture.keep_alive(context.daemon)
    refute_push "status", _, 150

    # A later join is given the current status.
    {:ok, %{"status" => %{"state" => "failed"}}, _} =
      subscribe_and_join(live(%{bearer: bearer(["runtime.read"])}), "runtime", %{})

    # The daemon goes away: unavailable at once.
    RuntimeEventsFixture.drop(context.daemon)
    assert_push "unavailable", %{"v" => 1, "reason" => "runtime_stream_closed"}
  end

  test "an observer that exits is pushed as unavailable, and the channel subscribes again",
       context do
    {:ok, _, _socket} =
      subscribe_and_join(live(%{bearer: bearer(["runtime.read"])}), "runtime", %{})

    connected(context.daemon)
    RuntimeEventsFixture.status(context.daemon, %{"state" => "stopped"})
    assert_push "status", _
    kill_observer()
    assert_push "unavailable", %{"reason" => "observer_restarted"}
    # The new observer opens its own stream; its first status is pushed when it comes.
    wait(fn -> length(RuntimeEventsFixture.requests(context.daemon)) == 2 end)
    connected(context.daemon)
    RuntimeEventsFixture.status(context.daemon, %{"state" => "stopped"})
    assert_push "status", %{"status" => %{"state" => "stopped"}}
  end

  test "a certificate alone, or a bearer without runtime.read, is refused before any observer",
       context do
    for assigns <- [
          %{certificate: @certificate},
          %{bearer: bearer(["runtime.write", "incus.native.read"]), certificate: @certificate}
        ] do
      assert {:error, %{reason: "unauthorized"}} =
               subscribe_and_join(live(assigns), "runtime", %{})
    end

    assert Observers.whereis(Macus.Live.Runtime, :runtime) == nil
    assert RuntimeEventsFixture.requests(context.daemon) == []
  end

  test "client events on the topic are refused", context do
    {:ok, _, socket} =
      subscribe_and_join(live(%{bearer: bearer(["runtime.read"])}), "runtime", %{})

    connected(context.daemon)
    ref = push(socket, "status", %{"state" => "ready"})
    assert_reply ref, :error, %{reason: "not_allowed"}
    ref = push(socket, "upgrade", %{})
    assert_reply ref, :error, %{reason: "not_allowed"}
    assert RuntimeEventsFixture.requests(context.daemon) == ["GET /v1/runtime/events HTTP/1.1"]
  end
end
