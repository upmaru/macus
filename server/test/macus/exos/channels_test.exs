defmodule Macus.ExOS.ChannelsTest do
  # The fixture endpoint and its hub have fixed names.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Macus.Configuration
  alias Macus.ExOS.{Channels, Client, Key, Owner}
  alias Macus.TestSupport.{ExOSChannels, ExOSRouter}
  alias Macus.TestSupport.ExOSChannels.Hub

  @activity "activity:vz-1"
  @workloads "workloads:vz-1"
  @read [scopes: ["executions.read"], api_version: "1"]
  @fast [heartbeat: 5_000, backoff: 20, backoff_cap: 80, timeout: 2_000]

  setup do
    root = Path.join(System.tmp_dir!(), "mxh-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    {:ok, key} = Key.create(state, uid)

    seed = %{
      "version" => 1,
      "host_id" => "vz",
      "domain" => "macus.internal",
      "targets" => ["vz-1"],
      "gateways" => [%{"id" => "macus", "keys" => [Key.seed_entry(key)]}]
    }

    {:ok, client} =
      Client.new(state, uid,
        key: key,
        gateway: "macus",
        audience: "vz",
        target: "vz-1",
        domain: "macus.internal"
      )

    start_supervised!({Hub, seed})
    %{client: client, path: Configuration.exos_socket(state), seed: seed, state: state, uid: uid}
  end

  describe "a join" do
    test "the owner signs both view scopes on this target and none on upgrade", ctx do
      endpoint(ctx)
      store = %Macus.Store{state: ctx.state, uid: ctx.uid, path: ""}
      conn = Plug.Test.conn(:get, "/control") |> Plug.Conn.put_private(:macus_store, store)
      assert {:ok, @activity, caller} = Owner.join(conn, ctx.client)
      {opts, identity} = Map.split(caller, [:scopes, :api_version])
      channels = start_supervised!({Channels, client: ctx.client, caller: identity})
      :ok = Channels.subscribe(channels, @activity, Map.to_list(opts))
      assert_receive {:exos_channel, ^channels, @activity, {:joined, nil}}, 2_000
      assert [upgrade] = logged(:upgrade)
      assert [join] = logged(:join)
      assert upgrade["principal"] == "macus:owner"
      assert upgrade["scopes"] == []
      assert join["principal"] == "macus:owner"
      assert join["method"] == "JOIN"
      assert join["path"] == "/" <> @activity
      assert join["scopes"] == ["approvals.decide", "journal.read"]
      assert join["api_version"] == "1"
    end

    test "carries its own assertion for the caller, and delivers the topic's events", ctx do
      endpoint(ctx)
      channels = channels(ctx)
      assert logged(:upgrade) == []

      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, ^channels, @activity, {:joined, nil}}, 2_000
      Hub.publish(@activity, 4)

      assert_receive {:exos_channel, ^channels, @activity,
                      {:event, "execution", %{"sequence" => 4, "stage" => "running"}}},
                     2_000

      assert [upgrade] = logged(:upgrade)
      assert [join] = logged(:join)

      for claims <- [upgrade, join] do
        assert claims["principal"] == "owner"
        assert claims["host"] == "macus.internal"
        assert claims["generation"] == 7
      end

      assert {upgrade["method"], upgrade["path"]} == {"GET", "/socket/websocket?vsn=2.0.0"}
      assert upgrade["scopes"] == []
      assert {join["method"], join["path"]} == {"JOIN", "/" <> @activity}
      assert {join["scopes"], join["api_version"]} == {["executions.read"], "1"}
      assert join["id"] != upgrade["id"]
    end

    test "that exOS refuses ends the topic, and one it could not decide is tried again", ctx do
      endpoint(ctx)
      channels = channels(ctx)

      :ok = Channels.subscribe(channels, "activity:other", @read)
      :ok = Channels.subscribe(channels, @workloads, scopes: ["workloads.read"])
      assert_receive {:exos_channel, _, @workloads, {:joined, nil}}, 2_000
      assert_receive {:exos_channel, _, "activity:other", {:joined, nil}}, 2_000
      :ok = Channels.unsubscribe(channels, "activity:other")

      Hub.refuse(:join, ["unknown_route"])
      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, _, @activity, {:refused, "unknown_route"}}, 2_000
      refute_receive {:exos_channel, _, @activity, _}, 200

      Hub.refuse(:join, ["keys_unavailable", "assertion_expired"])
      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, _, @activity, {:interrupted, :exos_unavailable}}, 2_000
      assert_receive {:exos_channel, _, @activity, {:interrupted, :exos_unavailable}}, 2_000
      assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 2_000

      # The other topic and the connection were never disturbed.
      refute_received {:exos_channel, _, @workloads, _}
      assert [_] = logged(:upgrade)
    end

    test "that is not answered is left and tried again", ctx do
      endpoint(ctx)
      Hub.refuse(:join, [:silent])
      channels = channels(ctx, timeout: 1_000)
      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, _, @activity, {:interrupted, :timeout}}, 5_000
      assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 15_000
    end

    test "that is never answered leaves nothing behind when it is tried again", ctx do
      websocket(ctx, &discard/1)
      # No heartbeat, which would not be answered either and end the connection.
      channels = channels(ctx, heartbeat: 60_000)
      :ok = Channels.subscribe(channels, @activity, @read)
      # The socket has time to open. Only the joins are given up soon.
      wait_until(fn -> :sys.get_state(channels).last_ref == 1 end)
      :sys.replace_state(channels, &put_in(&1.timing.timeout, 100))
      for _ <- 1..4, do: assert_receive({:exos_channel, _, _, {:interrupted, :timeout}}, 5_000)

      state = :sys.get_state(channels)
      # Each attempt was a join and a leave on the same connection.
      assert state.last_ref >= 8
      assert map_size(state.pending) <= 1

      :ok = Channels.unsubscribe(channels, @activity)
      assert %{pending: pending, link: nil} = :sys.get_state(channels)
      assert pending == %{}
    end

    test "with claims that cannot be signed is refused and never sent", ctx do
      endpoint(ctx)
      channels = channels(ctx)
      :ok = Channels.subscribe(channels, @activity, scopes: ["not a scope"])
      assert_receive {:exos_channel, _, @activity, {:refused, "invalid_request"}}, 2_000
      assert logged(:join) == []

      for {topic, cursor} <- [{"activity:a?after=1", nil}, {"a b", nil}, {@activity, -1}] do
        assert {:error, :invalid_topic} =
                 Channels.subscribe(channels, topic, [after: cursor] ++ @read)
      end
    end

    test "for another principal than the socket's is refused by the fixture", ctx do
      endpoint(ctx)
      upgrade = %{"gateway" => "macus", "principal" => "other", "host" => "macus.internal"}
      upgrade = Map.merge(upgrade, %{"target" => "vz-1", "generation" => 7})
      socket = %{assigns: %{upgrade: upgrade, after: nil}}

      request = %{host: "macus.internal", method: "JOIN", path: "/" <> @activity}
      request = Map.merge(request, %{headers: [], body: ""})
      caller = %{principal: "owner", generation: 7, scopes: []}
      deadline = System.monotonic_time(:millisecond) + 5_000
      {:ok, headers, nil} = Client.sign(ctx.client, caller, request, deadline)
      {_, assertion} = List.keyfind(headers, "exos-assertion", 0)
      params = %{"assertion" => assertion}

      assert {:error, %{"error" => %{"code" => "request_mismatch"}}} =
               ExOSChannels.admit_join(:join, @activity, params, socket)

      # The same assertion a second time, and one for another topic.
      assert {:error, %{"error" => %{"code" => "assertion_replayed"}}} =
               ExOSChannels.admit_join(:join, @activity, params, socket)

      assert {:error, %{"error" => %{"code" => "request_mismatch"}}} =
               ExOSChannels.admit_join(:join, @workloads, params, socket)
    end
  end

  describe "subscribers" do
    test "share one join, and the last one to go leaves the topic and the socket", ctx do
      endpoint(ctx)
      channels = channels(ctx)
      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 2_000
      Hub.publish(@activity, 1)
      assert_receive {:exos_channel, _, @activity, {:event, _, %{"sequence" => 1}}}, 2_000

      test = self()

      other =
        spawn(fn ->
          :ok = Channels.subscribe(channels, @activity, @read)
          relay(test)
        end)

      assert_receive {:other, {:exos_channel, _, @activity, {:joined, 1}}}, 2_000
      assert {:error, :conflict} = Channels.subscribe(channels, @activity, scopes: ["other"])
      assert {:error, :conflict} = Channels.subscribe(channels, @activity, [after: 0] ++ @read)

      Hub.publish(@activity, 2)
      assert_receive {:exos_channel, _, @activity, {:event, _, %{"sequence" => 2}}}, 2_000
      assert_receive {:other, {:exos_channel, _, _, {:event, _, %{"sequence" => 2}}}}, 2_000

      :ok = Channels.unsubscribe(channels, @activity)
      Hub.publish(@activity, 3)
      assert_receive {:other, {:exos_channel, _, _, {:event, _, %{"sequence" => 3}}}}, 2_000
      refute_received {:exos_channel, _, _, _}
      assert logged(:closed) == []

      Process.exit(other, :kill)
      wait_until(fn -> logged(:closed) != [] end)
      assert [%{"reason" => "{:shutdown, :left}"}] = logged(:closed)
      assert %{link: nil, timer: nil} = :sys.get_state(channels)
      assert [_] = logged(:join)

      # Asking again connects again.
      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 2_000
      assert [_, _] = logged(:upgrade)
    end
  end

  describe "a lost connection" do
    test "is opened again and the topic resumes after the last event delivered", ctx do
      pid = endpoint(ctx)
      channels = channels(ctx)
      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 2_000
      for n <- [1, 2], do: Hub.publish(@activity, n)
      assert_receive {:exos_channel, _, @activity, {:event, _, %{"sequence" => 2}}}, 2_000

      stop(pid)
      assert_receive {:exos_channel, _, @activity, {:interrupted, _}}, 5_000
      flush()
      for n <- [3, 4], do: Hub.publish(@activity, n)
      endpoint(ctx)

      assert_receive {:exos_channel, _, @activity, {:joined, 2}}, 5_000
      Hub.publish(@activity, 5)
      assert_receive {:exos_channel, _, @activity, {:event, _, %{"sequence" => 5}}}, 2_000
      # What the subscriber received since: each event once and in order.
      assert sequences() == [3, 4]

      assert %{"path" => "/activity:vz-1?after=2"} = List.last(logged(:join))
      ids = for {_, %{"id" => id}} <- Hub.log(), do: id
      assert ids == Enum.uniq(ids)
    end

    test "resumes from the cursor a subscriber brings", ctx do
      for n <- 1..3, do: Hub.publish(@activity, n)
      endpoint(ctx)
      channels = channels(ctx)
      :ok = Channels.subscribe(channels, @activity, [after: 1] ++ @read)
      assert_receive {:exos_channel, _, @activity, {:joined, 1}}, 2_000
      assert_receive {:exos_channel, _, @activity, {:event, _, %{"sequence" => 2}}}, 2_000
      assert_receive {:exos_channel, _, @activity, {:event, _, %{"sequence" => 3}}}, 2_000

      # An event that was already delivered is not delivered again.
      send(Hub.channel(@activity), {:push, "execution", %{"sequence" => 3}})
      send(Hub.channel(@activity), {:push, "snapshot", %{"items" => []}})
      assert_receive {:exos_channel, _, @activity, {:event, "snapshot", _}}, 2_000
      refute_received {:exos_channel, _, _, _}
    end

    test "is retried with a doubling, capped delay", ctx do
      channels = channels(ctx, backoff: 40, backoff_cap: 160)
      # When each was sent, because this process can see it later.
      :erlang.trace(channels, true, [:send, :monotonic_timestamp])
      :ok = Channels.subscribe(channels, @activity, @read)

      times =
        for _ <- 1..7 do
          assert_receive {:trace_ts, ^channels, :send,
                          {:exos_channel, _, @activity, {:interrupted, :exos_unavailable}}, _,
                          sent},
                         2_000

          System.convert_time_unit(sent, :native, :millisecond)
        end

      :erlang.trace(channels, false, [:send, :monotonic_timestamp])
      gaps = Enum.zip_with(tl(times), times, &-/2)
      # 40, 80, then 160 for as long as it takes.
      for {gap, least} <- Enum.zip(gaps, [40, 80, 160, 160, 160, 160]),
          do: assert(gap >= least - 5)

      assert %{delay: 160} = :sys.get_state(channels)

      endpoint(ctx)
      assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 5_000

      # The failed attempts were only read from the trace.
      drop_interruptions()

      # Once a connection has lasted, the next loss starts over.
      Process.sleep(200)
      :sys.replace_state(channels, &Map.put(&1, :timing, %{&1.timing | backoff_cap: 160}))
      send(channels, {:tcp_closed, Mint.HTTP.get_socket(:sys.get_state(channels).link.conn)})
      assert_receive {:exos_channel, _, @activity, {:interrupted, :exos_unavailable}}, 2_000
      assert %{delay: 40} = :sys.get_state(channels)
    end

    test "is noticed when a heartbeat is not answered", ctx do
      router = websocket(ctx, fn _socket -> Process.sleep(:infinity) end)
      channels = channels(ctx, heartbeat: 60)
      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, _, @activity, {:interrupted, :timeout}}, 2_000
      wait_until(fn -> length(ExOSRouter.requests(router)) >= 2 end)
    end

    test "stays open while heartbeats are answered", ctx do
      endpoint(ctx)
      channels = channels(ctx, heartbeat: 1_000)
      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 2_000
      # Heartbeats are the only messages after the join. The next one goes out
      # only when the last was answered.
      wait_until(fn -> :sys.get_state(channels).last_ref >= 5 end, 1_000)
      refute_received {:exos_channel, _, _, {:interrupted, _}}
      assert [_] = logged(:upgrade)
    end
  end

  describe "entries that exOS removed" do
    test "before the cursor of a join: the topic ends, and starts after a new cursor", ctx do
      for n <- 1..4, do: Hub.publish(@activity, n)
      Hub.prune(2)
      endpoint(ctx)
      channels = channels(ctx)
      :ok = Channels.subscribe(channels, @activity, [after: 1] ++ @read)
      assert_receive {:exos_channel, _, @activity, {:gap, 2}}, 2_000

      # It is never joined again by itself.
      refute_receive {:exos_channel, _, _, _}, 200
      assert joins() == ["?after=1"]

      # The caller's new snapshot was taken at sequence 3.
      :ok = Channels.subscribe(channels, @activity, [after: 3] ++ @read)
      assert received(4) == [{:joined, 3}, 4]
      assert joins() == ["?after=1", "?after=3"]
      # The socket closes with its last topic.
      assert_recovered_only(2)
    end

    test "exactly up to the cursor are not a gap", ctx do
      for n <- 1..4, do: Hub.publish(@activity, n)
      Hub.prune(2)
      endpoint(ctx)
      channels = channels(ctx)
      :ok = Channels.subscribe(channels, @activity, [after: 2] ++ @read)

      assert received(4) == [{:joined, 2}, 3, 4]
      assert joins() == ["?after=2"]
    end

    test "while joined: every subscriber is told, and nothing follows", ctx do
      endpoint(ctx)
      channels = channels(ctx)
      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 2_000
      Hub.publish(@activity, 1)
      assert received(1) == [1]

      test = self()

      spawn_link(fn ->
        :ok = Channels.subscribe(channels, @activity, @read)
        relay(test)
      end)

      assert_receive {:other, {:exos_channel, _, @activity, {:joined, 1}}}, 2_000

      Hub.prune(5)
      Hub.publish(@activity, 6)
      assert_receive {:exos_channel, _, @activity, {:gap, 5}}, 2_000
      assert_receive {:other, {:exos_channel, _, @activity, {:gap, 5}}}, 2_000
      refute_receive {:exos_channel, _, _, _}, 200
      refute_received {:other, _}

      assert joins() == [""]
      assert_recovered_only()
    end

    test "leave the other topics and the connection alone, whatever the gap names", ctx do
      endpoint(ctx)
      channels = channels(ctx)
      :ok = Channels.subscribe(channels, @workloads, scopes: ["workloads.read"])
      assert_receive {:exos_channel, _, @workloads, {:joined, nil}}, 2_000

      # The fixture's plain refusal names no position.
      Hub.refuse(:join, ["activity_gap"])
      :ok = Channels.subscribe(channels, @activity, [after: 1] ++ @read)
      assert_receive {:exos_channel, _, @activity, {:gap, nil}}, 2_000

      for {through, told} <- [
            {nil, nil},
            {"9", nil},
            {0, nil},
            {-1, nil},
            {9.0, nil},
            {9_007_199_254_740_992, nil},
            {2, 2},
            {9, 9}
          ] do
        :ok = Channels.subscribe(channels, @activity, [after: 3] ++ @read)
        assert_receive {:exos_channel, _, @activity, {:joined, 3}}, 2_000
        joins = joins()
        send(Hub.channel(@activity), {:push, "gap", ExOSChannels.gap(through)})
        assert_receive {:exos_channel, _, @activity, {:gap, ^told}}, 2_000
        refute_receive {:exos_channel, _, @activity, _}, 60
        assert joins() == joins
      end

      refute_received {:exos_channel, _, @workloads, _}
      assert_recovered_only()
    end
  end

  test "a push of an unknown name is delivered and moves the cursor too", ctx do
    endpoint(ctx)
    channels = channels(ctx)
    :ok = Channels.subscribe(channels, @activity, [after: 5] ++ @read)
    assert_receive {:exos_channel, _, @activity, {:joined, 5}}, 2_000
    send(Hub.channel(@activity), {:push, "unheard_of", %{"sequence" => 7}})

    assert_receive {:exos_channel, _, @activity, {:event, "unheard_of", %{"sequence" => 7}}},
                   2_000

    send(Hub.channel(@activity), :stop)
    assert_receive {:exos_channel, _, @activity, {:joined, 7}}, 2_000
    assert joins() == ["?after=5", "?after=7"]
  end

  describe "a channel" do
    test "is renewed with new assertions and outlives its first deadline", ctx do
      endpoint(ctx)
      Hub.publish(@activity, 1)
      # It is renewed after two seconds, and its first deadline comes two seconds later.
      channels = channels(ctx, lifetime: 4_000)
      :ok = Channels.subscribe(channels, @activity, [after: 0] ++ @read)
      assert_receive {:exos_channel, _, @activity, {:event, _, %{"sequence" => 1}}}, 2_000
      refute_receive {:exos_channel, _, _, {:interrupted, _}}, 4_500
      wait_until(fn -> length(logged(:renew)) >= 2 end)

      Hub.publish(@activity, 2)
      assert_receive {:exos_channel, _, @activity, {:event, _, %{"sequence" => 2}}}, 2_000
      assert [_] = logged(:join)
      assert [first, second | _] = logged(:renew)
      # exOS binds a renewal to the cursor of the join.
      for renewal <- [first, second], do: assert(renewal["path"] == "/activity:vz-1?after=0")
      assert first["id"] != second["id"]
    end

    test "whose renewal is refused, or that exOS closes, is joined again", ctx do
      endpoint(ctx)
      channels = channels(ctx, lifetime: 4_000)
      Hub.refuse(:renew, ["unknown_route"])
      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 2_000
      assert_receive {:exos_channel, _, @activity, {:interrupted, :closed}}, 5_000
      assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 2_000

      send(Hub.channel(@activity), :stop)
      assert_receive {:exos_channel, _, @activity, {:interrupted, :closed}}, 2_000
      assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 2_000

      Process.exit(Hub.channel(@activity), :kill)
      assert_receive {:exos_channel, _, @activity, {:interrupted, :closed}}, 2_000
      assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 2_000
      assert [_] = logged(:upgrade)
    end
  end

  describe "an upgrade" do
    test "that exOS refuses ends every topic without another attempt", ctx do
      endpoint(ctx)
      Hub.refuse(:upgrade, [{401, "unknown_key"}])
      channels = channels(ctx)
      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, _, @activity, {:refused, "unknown_key"}}, 2_000
      Process.sleep(200)
      assert logged(:upgrade) == []
      assert %{link: nil, timer: nil, topics: topics} = :sys.get_state(channels)
      assert topics == %{}
    end

    test "that exOS cannot decide yet is tried again", ctx do
      endpoint(ctx)
      Hub.refuse(:upgrade, [{503, "keys_unavailable"}, {502, "exos_unavailable"}])
      channels = channels(ctx)
      :ok = Channels.subscribe(channels, @activity, @read)
      for _ <- 1..2, do: assert_receive({:exos_channel, _, _, {:interrupted, _}}, 2_000)
      assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 2_000
    end

    test "signed by a key exOS does not know, or for another host, is refused", ctx do
      endpoint(ctx)
      {:ok, signer, _} = Teals.MLDSA65.generate_key()
      forged = %{ctx.client | key: %{ctx.client.key | signer: signer}}

      for {client, code} <- [
            {forged, "signature_invalid"},
            {%{ctx.client | domain: "other.internal"}, "host_not_routed"}
          ] do
        channels = channels(%{ctx | client: client})
        :ok = Channels.subscribe(channels, @activity, @read)
        assert_receive {:exos_channel, ^channels, @activity, {:refused, ^code}}, 2_000
      end
    end

    test "that is never answered times out", ctx do
      {:ok, _} =
        ExOSRouter.start_link(
          path: ctx.path,
          seed: ctx.seed,
          handler: fn _ -> {:raw, fn _ -> Process.sleep(:infinity) end} end
        )

      channels = channels(ctx, timeout: 100)
      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, _, @activity, {:interrupted, :timeout}}, 2_000
    end
  end

  test "frames that are not Channels V2, or never end, close the connection", ctx do
    for frame <- [
          text("not json"),
          text(~s({"topic":"x"})),
          text(~s([null,null,"t","e"])),
          <<0x82, 1, 0>>,
          # A frame of 8 MiB, of which more than the limit arrives.
          [<<0x81, 127, 8_388_608::64>>, :binary.copy("a", 1_200_000)]
        ] do
      File.rm(ctx.path)

      websocket(ctx, fn socket ->
        :gen_tcp.send(socket, frame)
        Process.sleep(:infinity)
      end)

      channels = channels(ctx)
      :ok = Channels.subscribe(channels, @activity, @read)
      assert_receive {:exos_channel, ^channels, _, {:interrupted, :invalid_response}}, 3_000
    end
  end

  test "logs, state and crash reports show no key, assertion or event", ctx do
    endpoint(ctx)

    log =
      capture_log(fn ->
        channels = channels(ctx)
        :ok = Channels.subscribe(channels, @activity, @read)
        assert_receive {:exos_channel, _, @activity, {:joined, nil}}, 2_000
        send(Hub.channel(@activity), {:push, "execution", %{"note" => "workload-secret"}})
        assert_receive {:exos_channel, _, @activity, {:event, _, _}}, 2_000

        status = inspect(:sys.get_status(channels), limit: :infinity, printable_limit: :infinity)
        refute status =~ "v1."
        refute status =~ "workload-secret"

        state = inspect(:sys.get_state(channels), limit: :infinity, printable_limit: :infinity)
        refute state =~ ~r/v1\.[A-Za-z0-9_-]{20}/
        refute state =~ "workload-secret"

        monitor = Process.monitor(channels)
        # An impossible state, so that the next message crashes the process.
        :sys.replace_state(channels, &%{&1 | topics: :broken})
        catch_exit(Channels.subscribe(channels, "activity:workload-secret", @read))
        assert_receive {:DOWN, ^monitor, :process, _, _}, 2_000
      end)

    refute log =~ ~r/v1\.[A-Za-z0-9_-]{20}/
  end

  test "only the activity topic of /live starts a Channels client" do
    assert ["lib/macus/live/activity.ex"] =
             for(
               file <- Path.wildcard("lib/**/*.ex"),
               file != "lib/macus/exos/channels.ex",
               File.read!(file) =~ ~r/(ExOS\.Channels|\bChannels)(\.start_link|,)/,
               do: file
             )
  end

  defp channels(ctx, timing \\ []) do
    options = [
      client: ctx.client,
      caller: %{principal: "owner", generation: 7},
      timing: Keyword.merge(@fast, timing)
    ]

    start_supervised!({Channels, options}, id: make_ref(), restart: :temporary)
  end

  defp endpoint(ctx) do
    pid = ExOSChannels.start(ctx.path)
    on_exit(fn -> stop(pid) end)
    pid
  end

  defp stop(pid) do
    if Process.alive?(pid), do: Supervisor.stop(pid, :shutdown, 5_000)
  catch
    :exit, _ -> :ok
  end

  # A router that accepts the upgrade and then does only what `fun` does.
  defp websocket(ctx, fun) do
    {:ok, router} =
      ExOSRouter.start_link(
        path: ctx.path,
        seed: ctx.seed,
        handler: fn request ->
          {_, key} = List.keyfind(request.headers, "sec-websocket-key", 0)
          accept = :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")

          {:raw,
           fn socket ->
             :ok =
               :gen_tcp.send(socket, [
                 "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\n",
                 "connection: Upgrade\r\nsec-websocket-accept: ",
                 Base.encode64(accept),
                 "\r\n\r\n"
               ])

             fun.(socket)
           end}
        end
      )

    router
  end

  defp drop_interruptions do
    receive do
      {:exos_channel, _, _, {:interrupted, _}} -> drop_interruptions()
    after
      0 -> :ok
    end
  end

  # Reads, so that the sender never waits for room, and answers nothing.
  defp discard(socket) do
    with {:ok, _} <- :gen_tcp.recv(socket, 0), do: discard(socket)
  end

  defp text(text) when byte_size(text) < 126, do: [<<0x81, byte_size(text)>>, text]

  defp logged(kind), do: for({^kind, entry} <- Hub.log(), do: entry)

  # Where each join of the activity topic started.
  defp joins do
    for %{"path" => "/" <> @activity <> cursor} <- logged(:join), do: cursor
  end

  # What the topic's subscriber received, in order, up to the event `last`.
  defp received(last) do
    receive do
      {:exos_channel, _, @activity, {:event, _, %{"sequence" => ^last}}} -> [last]
      {:exos_channel, _, @activity, {:event, _, %{"sequence" => n}}} -> [n | received(last)]
      {:exos_channel, _, @activity, event} -> [event | received(last)]
    after
      5_000 -> flunk("event #{last} did not arrive")
    end
  end

  # The upgrades were the only requests, so nothing was submitted, and every
  # assertion was signed for reading and used once.
  defp assert_recovered_only(upgrades \\ 1) do
    assert logged(:request) == List.duplicate({"GET", "/socket/websocket"}, upgrades)
    joins = logged(:join)
    ids = for %{"id" => id} <- joins, do: id
    assert ids == Enum.uniq(ids)
    scopes = for %{"path" => "/" <> @activity <> _} = join <- joins, do: join["scopes"]
    assert Enum.uniq(scopes) == [["executions.read"]]
  end

  defp sequences do
    receive do
      {:exos_channel, _, _, {:event, _, %{"sequence" => n}}} -> [n | sequences()]
      {:exos_channel, _, _, _} -> sequences()
    after
      0 -> []
    end
  end

  defp flush do
    receive do
      {:exos_channel, _, _, _} -> flush()
    after
      0 -> :ok
    end
  end

  defp relay(test) do
    receive do
      message -> send(test, {:other, message})
    end

    relay(test)
  end

  defp wait_until(check, attempts \\ 200) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("condition not met in time")
      true -> Process.sleep(10) && wait_until(check, attempts - 1)
    end
  end
end
