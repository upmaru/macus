defmodule MacusWeb.AccessChannelTest do
  # The access channel over the application's Macus.Live.AccessLog.
  use ExUnit.Case, async: false
  import Phoenix.ChannelTest
  import ExUnit.CaptureLog

  @endpoint MacusWeb.Endpoint

  alias Macus.Live.AccessLog

  @certificate %{fingerprint: String.duplicate("ab", 32), certificate: "der"}
  @all_scopes ~w(incus.read incus.write incus.exec incus.delete runtime.read runtime.write
                 runtime.delete incus.native.read incus.native.write incus.native.delete
                 incus.native.admin)

  setup do
    :sys.get_state(AccessLog)
    :ok
  end

  defp live(assigns),
    do: socket(MacusWeb.LiveSocket, nil, Map.merge(%{bearer: nil, certificate: nil}, assigns))

  defp bearer(principal, scopes),
    do: %{principal: principal, owner_key: "k", scopes: scopes}

  defp local, do: bearer("macus-local-cli", ~w(runtime.read runtime.write runtime.delete))

  defp subscribers, do: map_size(:sys.get_state(AccessLog).subscribers)

  # Monitors the channel and waits until the channel has the monitor. A
  # monitor is a signal, and signals are ordered only between two processes:
  # what `AccessLog` sends the channel afterwards can overtake it. The channel
  # would then exit first, and the monitor would report `:noproc` instead of
  # the reason. The channel answers this call after it has the monitor.
  defp monitor_channel(%{channel_pid: channel}) do
    Process.unlink(channel)
    ref = Process.monitor(channel)
    :sys.get_state(channel)
    {channel, ref}
  end

  # A record as a client receives it: the payload encoded as the
  # serializer does.
  defp encoded(payload), do: Jason.encode!(payload)

  test "a certificate of either scope or any other bearer credential is refused" do
    before = subscribers()

    # A docker-only certificate is no certificate on the socket, so it can
    # only arrive as one of the bearer-only cases.
    for assigns <- [
          %{certificate: @certificate},
          %{certificate: @certificate, bearer: bearer("owner", ["runtime.read"])},
          %{bearer: bearer("owner", ["runtime.read"])},
          %{bearer: bearer("macus-local", @all_scopes)},
          %{certificate: @certificate, bearer: bearer("admin", @all_scopes)}
        ] do
      assert {:error, %{reason: "unauthorized"}} =
               subscribe_and_join(live(assigns), "access", %{})
    end

    assert subscribers() == before
  end

  test "the owner-local credential joins, with or without a certificate, and is pushed records as written" do
    prefix = "{\"v\":1,\"id\":\"#{System.unique_integer([:positive])}-"
    lines = for n <- 1..3, do: prefix <> "#{n}\",\"path\":\"/1.0\"}"
    Enum.each(lines, &AccessLog.publish/1)
    :sys.get_state(AccessLog)

    {:ok, reply, _socket} = subscribe_and_join(live(%{bearer: local()}), "access", %{})
    assert %{"v" => 1, "records" => records} = reply
    # Each record is its line byte for byte.
    assert encoded(Enum.take(records, -3)) == "[" <> Enum.join(lines, ",") <> "]"

    {:ok, _, _socket} =
      subscribe_and_join(live(%{bearer: local(), certificate: @certificate}), "access", %{})

    line = prefix <> "4\",\"path\":\"/1.0/instances\"}"
    AccessLog.publish(line)
    # One push per channel, each with the new record only.
    for _ <- 1..2 do
      assert_push "records", %{"v" => 1, "records" => pushed}, 1_000
      assert encoded(pushed) == "[" <> line <> "]"
    end
  end

  test "client events are refused" do
    {:ok, _, socket} = subscribe_and_join(live(%{bearer: local()}), "access", %{})

    for event <- ["records", "subscribe", "filter"] do
      ref = push(socket, event, %{"since" => 0})
      assert_reply ref, :error, %{reason: "not_allowed"}
    end
  end

  test "the channel closes when the records process restarts, and the client can rejoin" do
    {:ok, _, socket} = subscribe_and_join(live(%{bearer: local()}), "access", %{})
    {channel, ref} = monitor_channel(socket)

    access = Process.whereis(AccessLog)
    Process.exit(access, :kill)
    assert_receive {:DOWN, ^ref, :process, ^channel, {:shutdown, :access_restarted}}, 1_000

    # The application supervisor starts it again, with no subscribers.
    wait = fn wait ->
      case Process.whereis(AccessLog) do
        pid when is_pid(pid) and pid != access -> pid
        _ -> Process.sleep(10) && wait.(wait)
      end
    end

    wait.(wait)
    assert {:ok, %{"v" => 1}, _} = subscribe_and_join(live(%{bearer: local()}), "access", %{})
  end

  test "a subscriber whose socket falls behind has its channel closed and can rejoin" do
    {:ok, _, socket} = subscribe_and_join(live(%{bearer: local()}), "access", %{})
    {channel, ref} = monitor_channel(socket)

    # This process is the socket here: messages it has not read stand for
    # pushes queued behind a stalled write.
    for n <- 1..AccessLog.max_queued(), do: send(self(), {:queued, n})

    log =
      capture_log(fn ->
        AccessLog.publish("{\"v\":1}")
        assert_receive {:DOWN, ^ref, :process, ^channel, {:shutdown, :overrun}}, 1_000
      end)

    assert log =~ "Live access subscriber bearer credential of macus-local-cli disconnected"
    refute_received %Phoenix.Socket.Message{event: "records"}

    for n <- 1..AccessLog.max_queued(), do: assert_received({:queued, ^n})
    assert {:ok, %{"v" => 1}, _} = subscribe_and_join(live(%{bearer: local()}), "access", %{})
  end
end
