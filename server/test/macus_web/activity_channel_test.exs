defmodule MacusWeb.ActivityChannelTest do
  # The activity topic of /live against a fixture exOS. The fixture endpoint,
  # its hub, the observers and the application environment are global.
  use ExUnit.Case, async: false
  import Phoenix.ChannelTest

  @moduletag capture_log: true
  @endpoint MacusWeb.Endpoint

  alias Macus.Auth.Bearer
  alias Macus.{Configuration, Store}
  alias Macus.ExOS.{Client, Key}
  alias Macus.Live.{Activity, Observers}
  alias Macus.Store.{AgentClients, BearerTokens, WorkloadRoutes}
  alias Macus.TestSupport.{AuthFixtures, ExOSChannels, StoreFixtures}
  alias Macus.TestSupport.ExOSChannels.Hub

  @topic "activity:vz-1"
  @claude "agent:claude"
  @fast [heartbeat: 5_000, backoff: 20, backoff_cap: 80, timeout: 2_000]

  setup do
    root = Path.join("/private/tmp", "mxl-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {dir, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(dir, uid)
    AuthFixtures.store!(dir, [])
    {:ok, state} = Configuration.new(dir)
    StoreFixtures.projects!(state, uid)
    {:ok, key} = Key.create(state, uid)

    names = [gateway: "macus", audience: "vz", target: "vz-1", domain: "macus.internal"]
    {:ok, client} = Client.new(state, uid, [key: key] ++ names)
    put_env(Macus.MCP.ExOS, client: {__MODULE__, :client, [client]})
    put_env(Macus.Live, backoff: 20, max_backoff: 80)
    configure([])
    on_exit(&kill_observers/0)

    seed = %{
      "version" => 1,
      "host_id" => "vz",
      "domain" => "macus.internal",
      "targets" => ["vz-1"],
      "gateways" => [%{"id" => "macus", "keys" => [Key.seed_entry(key)]}]
    }

    start_supervised!({Hub, seed})
    ctx = %{state: state, uid: uid, path: Configuration.exos_socket(state)}
    Map.put(ctx, :endpoint, endpoint(ctx))
  end

  def client(client), do: {:ok, client}

  describe "the view" do
    test "is every page of the snapshot, and then each event once", ctx do
      switch!(ctx, "exos")
      Hub.page(2)
      commit(1, "a", "running")
      commit(2, "b", "succeeded")
      commit(3, "c", "not_submitted", %{"reason" => "approval_denied"})
      commit(4, "a", "indeterminate")
      commit(5, "d", "recorded")

      {reply, _socket} = join!(agent!(ctx, "claude"))
      assert reply == %{"v" => 1, "pending" => true}

      assert_push "upsert", view, 2_000

      assert view == %{
               "v" => 1,
               "complete" => true,
               "sequence" => 5,
               "executions" => [
                 %{"execution_id" => "b", "stage" => "succeeded", "sequence" => 2},
                 %{
                   "execution_id" => "c",
                   "stage" => "not_submitted",
                   "sequence" => 3,
                   "reason" => "approval_denied"
                 },
                 %{"execution_id" => "a", "stage" => "indeterminate", "sequence" => 4},
                 %{"execution_id" => "d", "stage" => "recorded", "sequence" => 5}
               ]
             }

      for {sequence, stage} <- [{6, "running"}, {7, "succeeded"}],
          do: commit(sequence, "d", stage)

      assert transitions(2) == [{6, "d", "running"}, {7, "d", "succeeded"}]
      refute_push _, _, 100

      # Each page and the join have their own assertion for this caller.
      assert [first, second] = logged(:snapshot)
      assert [join] = logged(:join)
      assert first["path"] == "/executions"
      assert "/executions?next=XCP." <> _ = second["path"]
      assert join["path"] == "/activity:vz-1?after=5"
      assert length(Enum.uniq_by([first, second, join], & &1["id"])) == 3

      for claims <- [first, second, join] do
        assert claims["principal"] == @claude
        assert claims["scopes"] == ["executions.read"]
        assert claims["api_version"] == "1"
        assert claims["target"] == "vz-1"
      end

      assert_nothing_submitted()
    end

    test "is given whole to a second socket of the same token", ctx do
      switch!(ctx, "exos")
      token = agent!(ctx, "claude")
      commit(1, "a", "running")
      {_, _} = join!(token)
      assert_push "upsert", %{"complete" => true}, 2_000

      {reply, _} = join!(token)

      assert reply == %{
               "v" => 1,
               "sequence" => 1,
               "executions" => [
                 %{"execution_id" => "a", "stage" => "running", "sequence" => 1}
               ]
             }

      assert [_] = logged(:snapshot)
    end

    test "has a transition that is committed while the snapshot is read exactly once", ctx do
      switch!(ctx, "exos")
      Hub.page(1)
      for {id, n} <- Enum.with_index(~w(a b c), 1), do: commit(n, id, "running")

      # After the first page, after the last, and one of an execution on a page
      # that was read already and of one that was not.
      Hub.answered([
        fn ->
          commit(4, "a", "succeeded")
          commit(5, "c", "failed")
        end,
        fn -> :ok end,
        fn -> commit(6, "new", "recorded") end
      ])

      {_, _} = join!(agent!(ctx, "claude"))
      assert_push "upsert", %{"complete" => true, "sequence" => 3, "executions" => shown}, 2_000
      assert Enum.map(shown, & &1["stage"]) == ["running", "running", "running"]

      assert transitions(3) == [{4, "a", "succeeded"}, {5, "c", "failed"}, {6, "new", "recorded"}]
      refute_push _, _, 100
      assert [%{"path" => "/activity:vz-1?after=3"}] = logged(:join)
      assert_nothing_submitted()
    end

    test "never has an execution of another caller", ctx do
      switch!(ctx, "exos")
      claude = agent!(ctx, "claude")
      codex = agent!(ctx, "codex")
      commit(1, "theirs", "running", %{}, "agent:codex")
      commit(2, "mine", "running")

      {_, mine} = join!(claude)
      {_, theirs} = join!(codex)
      commit(3, "theirs", "succeeded", %{}, "agent:codex")
      commit(4, "mine", "succeeded")
      commit(5, "last", "recorded", %{}, "agent:codex")
      commit(6, "end", "recorded")

      ids = fn socket, last ->
        ref = socket.join_ref
        collect(ref, last, [])
      end

      assert Enum.uniq(ids.(mine, "end")) == ["mine", "end"]
      assert Enum.uniq(ids.(theirs, "last")) == ["theirs", "last"]

      readers = for claims <- logged(:snapshot) ++ logged(:join), do: claims["principal"]
      assert Enum.sort(readers) == [@claude, @claude, "agent:codex", "agent:codex"]
      assert_nothing_submitted()
    end

    test "is replaced now and then, which shows what a changed grant hides", ctx do
      switch!(ctx, "exos")
      configure(refresh_ms: 2_000)
      Hub.page(1)
      commit(1, "a", "running")
      commit(2, "b", "running")
      {_, _} = join!(agent!(ctx, "claude"))
      assert_push "upsert", %{"complete" => true, "sequence" => 2}, 2_000

      # While the pages of the next snapshot are read, `b` moves on.
      Hub.forget("a")
      commit(3, "c", "recorded")
      assert transitions(1) == [{3, "c", "recorded"}]
      Hub.answered([fn -> commit(4, "b", "succeeded") end])
      # The first refresh left time for the above. The later ones come sooner.
      configure(refresh_ms: 300)

      assert_push "remove", removed, 5_000
      assert %{"v" => 1, "executions" => ["a"]} = removed
      assert transitions(1) == [{4, "b", "succeeded"}]
      wait_until(fn -> length(logged(:snapshot)) >= 8 end, 1_000)
      refute_push _, _, 50
      assert [_] = logged(:join)
      assert_nothing_submitted()
    end
  end

  test "nothing is shown while the topic is not joined, whatever a snapshot says", ctx do
    switch!(ctx, "exos")
    commit(1, "a", "running")
    # The join is refused for now, and snapshots are answered.
    Hub.refuse(:join, List.duplicate("keys_unavailable", 5))
    {_, _} = join!(agent!(ctx, "claude"))
    assert_push event, payload, 2_000
    assert {"unavailable", %{"reason" => "exos_unavailable"}} = {event, payload}
    assert_push event, payload, 5_000
    assert {"upsert", %{"complete" => true, "sequence" => 1}} = {event, payload}
    assert Hub.refusal(:join) == :ok

    Hub.refuse(:join, List.duplicate("keys_unavailable", 5))
    asked = length(logged(:snapshot))
    send(Hub.channel(@topic), :stop)
    assert_push "unavailable", %{"reason" => "exos_unavailable"}, 2_000
    assert_push event, payload, 5_000
    assert {"upsert", %{"complete" => true, "sequence" => 1}} = {event, payload}
    # One snapshot, read after the topic was joined again.
    assert Hub.refusal(:join) == :ok
    assert length(logged(:snapshot)) == asked + 1
    assert [{:snapshot, _}, {:join, _} | _] = reads()
    assert_nothing_submitted()
  end

  test "an event that a newer snapshot already holds is not shown again", ctx do
    switch!(ctx, "exos")
    configure(refresh_ms: 200)
    commit(1, "a", "recorded")
    {_, _} = join!(agent!(ctx, "claude"))
    assert_push "upsert", %{"complete" => true}, 2_000

    events =
      for {sequence, stage} <- [{2, "running"}, {3, "succeeded"}] do
        silently(fn -> commit(sequence, "a", stage) end)
        %{"sequence" => sequence, "execution_id" => "a", "stage" => stage}
      end

    assert_push "upsert", payload, 2_000
    assert %{"sequence" => sequence, "executions" => [_]} = payload
    # The refresh can fall between the two commits.
    if sequence == 2, do: assert(transitions(1) == [{3, "a", "succeeded"}])

    for event <- events, do: send(Hub.channel(@topic), {:push, "execution", event})
    commit(4, "b", "recorded")
    assert transitions(1) == [{4, "b", "recorded"}]
    assert_nothing_submitted()
  end

  test "an event that says nothing of an execution ends the view", ctx do
    switch!(ctx, "exos")
    commit(1, "a", "running")
    {_, _} = join!(agent!(ctx, "claude"))
    assert_push "upsert", %{"complete" => true}, 2_000

    send(Hub.channel(@topic), {:push, "unheard_of", %{"sequence" => 2}})
    refute_push _, _, 100
    send(Hub.channel(@topic), {:push, "execution", %{"sequence" => 3, "stage" => "running"}})
    assert_push "unavailable", %{"reason" => "invalid_response"}, 2_000
    assert_push "upsert", %{"complete" => true, "sequence" => 1}, 2_000
    assert_nothing_submitted()
  end

  describe "a gap" do
    test "at the join: the subscriber is told, and a new snapshot is followed", ctx do
      switch!(ctx, "exos")
      commit(1, "a", "running")
      commit(2, "b", "running")

      Hub.answered([
        fn ->
          commit(3, "a", "succeeded")
          Hub.prune(3)
        end
      ])

      {_, _} = join!(agent!(ctx, "claude"))
      assert_push "unavailable", %{"reason" => "activity_gap"}, 2_000
      assert_push "upsert", %{"complete" => true, "sequence" => 3, "executions" => shown}, 2_000
      assert [{"b", "running"}, {"a", "succeeded"}] = stages(shown)

      commit(4, "b", "succeeded")
      assert transitions(1) == [{4, "b", "succeeded"}]
      assert joins() == ["?after=2", "?after=3"]
      assert_nothing_submitted()
    end

    test "while joined: the view is discarded before the new one", ctx do
      switch!(ctx, "exos")
      commit(1, "a", "running")
      commit(2, "b", "running")
      {_, _} = join!(agent!(ctx, "claude"))
      assert_push "upsert", %{"complete" => true, "sequence" => 2}, 2_000

      # What happened to `a` is lost to the feed, and `b` is not shown any more.
      Hub.forget("b")
      silently(fn -> commit(4, "a", "succeeded") end)
      Hub.prune(5)

      assert_push "unavailable", %{"reason" => "activity_gap"}, 2_000
      assert_push "upsert", %{"complete" => true, "sequence" => 5, "executions" => shown}, 2_000
      assert stages(shown) == [{"a", "succeeded"}]
      refute_push _, _, 100
      assert joins() == ["?after=2", "?after=5"]
      assert_nothing_submitted()
    end

    test "during the recovery from one: it starts over", ctx do
      switch!(ctx, "exos")
      commit(1, "a", "running")
      {_, _} = join!(agent!(ctx, "claude"))
      assert_push "upsert", %{"complete" => true, "sequence" => 1}, 2_000

      Hub.answered([
        fn ->
          commit(8, "a", "succeeded")
          Hub.prune(9)
        end
      ])

      Hub.prune(5)
      assert_push "unavailable", %{"reason" => "activity_gap"}, 2_000
      # Nothing is shown between the two gaps.
      assert_push event, payload, 2_000
      assert {"upsert", %{"complete" => true, "sequence" => 9}} = {event, payload}
      assert stages(payload["executions"]) == [{"a", "succeeded"}]
      assert joins() == ["?after=1", "?after=5", "?after=9"]
      assert_nothing_submitted()
    end
  end

  describe "a snapshot" do
    test "that expired between two pages is read again from the first", ctx do
      switch!(ctx, "exos")
      Hub.page(1)
      for {id, n} <- Enum.with_index(~w(a b c), 1), do: commit(n, id, "running")
      Hub.refuse(:snapshot, [:ok, {410, "snapshot_expired"}])
      Hub.answered([fn -> commit(4, "a", "succeeded") end])

      {_, _} = join!(agent!(ctx, "claude"))
      assert_push "upsert", %{"complete" => true, "sequence" => 4, "executions" => shown}, 2_000

      # The page from before is not in it.
      assert stages(shown) == [{"b", "running"}, {"c", "running"}, {"a", "succeeded"}]

      assert ["/executions", "/executions", "/executions?" <> second, "/executions?" <> third] =
               for(%{"path" => path} <- logged(:snapshot), do: path)

      assert second != third
      assert length(requests()) == 6
      assert_nothing_submitted()
    end

    test "that keeps expiring is given up for a while", ctx do
      switch!(ctx, "exos")
      put_env(Macus.Live, backoff: 60_000)
      commit(1, "a", "running")
      Hub.refuse(:snapshot, List.duplicate({410, "snapshot_expired"}, 10))
      {_, _} = join!(agent!(ctx, "claude"))
      assert_push "unavailable", %{"reason" => "snapshot_expired"}, 2_000
      refute_push _, _, 100
      assert requests() == List.duplicate({"GET", "/executions"}, 3)
    end

    test "that exOS refuses is asked for again later", ctx do
      switch!(ctx, "exos")
      Hub.refuse(:snapshot, [{403, "execution_forbidden"}])
      {_, _} = join!(agent!(ctx, "claude"))
      assert_push "unavailable", %{"reason" => "execution_forbidden"}, 2_000
      assert_push "upsert", %{"complete" => true, "executions" => []}, 2_000
      # The caller's first execution continues the empty view.
      commit(1, "a", "running")
      assert transitions(1) == [{1, "a", "running"}]
      assert joins() == ["?after=0"]
      assert_nothing_submitted()
    end
  end

  test "a restart of exOS shows, and the topic goes on from a new snapshot", ctx do
    switch!(ctx, "exos")
    commit(1, "a", "running")
    {_, _} = join!(agent!(ctx, "claude"))
    assert_push "upsert", %{"complete" => true, "sequence" => 1}, 2_000
    commit(2, "a", "indeterminate")
    assert transitions(1) == [{2, "a", "indeterminate"}]

    stop(ctx.endpoint)
    assert_push "unavailable", %{"reason" => "exos_unavailable"}, 5_000
    commit(3, "a", "succeeded")
    endpoint(ctx)

    assert_push "upsert", %{"complete" => true, "sequence" => 3, "executions" => shown}, 5_000
    assert stages(shown) == [{"a", "succeeded"}]
    # What the join replayed is in the snapshot, so it is not shown again.
    commit(4, "b", "recorded")
    assert transitions(1) == [{4, "b", "recorded"}]
    assert joins() == ["?after=1", "?after=2"]
    assert_nothing_submitted()
  end

  describe "after an interruption" do
    test "an execution that exOS stopped showing meanwhile does not come back", ctx do
      switch!(ctx, "exos")
      commit(1, "a", "running")
      commit(2, "b", "running")
      {_, _} = join!(agent!(ctx, "claude"))
      assert_push "upsert", %{"complete" => true, "sequence" => 2}, 2_000

      stop(ctx.endpoint)
      assert_push "unavailable", %{"reason" => "exos_unavailable"}, 5_000
      Hub.forget("a")
      endpoint(ctx)

      # The first thing shown is the new snapshot, not the view held before.
      assert_push event, payload, 5_000
      assert {"upsert", %{"complete" => true, "executions" => shown}} = {event, payload}
      assert stages(shown) == [{"b", "running"}]
      refute_push _, _, 50
      assert_nothing_submitted()
    end

    test "an event during the new snapshot is shown once, and nothing before it", ctx do
      switch!(ctx, "exos")
      Hub.page(1)
      commit(1, "a", "running")
      commit(2, "b", "running")
      {_, _} = join!(agent!(ctx, "claude"))
      assert_push "upsert", %{"complete" => true, "sequence" => 2}, 2_000

      # Both pages are as of sequence 2, and `b` moves on after each of them.
      test = self()

      Hub.answered([
        fn ->
          commit(3, "b", "indeterminate")
          Process.sleep(100)
          send(test, :first_page)
        end,
        fn ->
          commit(4, "b", "succeeded")
          Process.sleep(100)
          send(test, {:second_page, self()})
          assert_receive :answer, 2_000
        end
      ])

      send(Hub.channel(@topic), :stop)
      assert_push "unavailable", %{"reason" => "exos_unavailable"}, 2_000
      assert_receive :first_page, 2_000
      # The second page is held back, so that nothing may be shown yet.
      assert_receive {:second_page, page}, 2_000
      refute_push _, _, 50
      send(page, :answer)

      assert_push event, payload, 2_000
      assert {"upsert", %{"complete" => true, "sequence" => 4} = view} = {event, payload}
      assert stages(view["executions"]) == [{"a", "running"}, {"b", "succeeded"}]
      commit(5, "c", "recorded")
      assert transitions(1) == [{5, "c", "recorded"}]
      assert joins() == ["?after=2", "?after=2"]
      assert_nothing_submitted()
    end

    test "another one during the new snapshot starts it over", ctx do
      switch!(ctx, "exos")
      Hub.page(1)
      commit(1, "a", "running")
      commit(2, "b", "running")
      {_, _} = join!(agent!(ctx, "claude"))
      assert_push "upsert", %{"complete" => true, "sequence" => 2}, 2_000

      # The topic is lost again after the first page, which still had `a`.
      Hub.answered([
        fn ->
          commit(3, "b", "succeeded")
          Hub.forget("a")
          send(Hub.channel(@topic), :stop)
        end
      ])

      send(Hub.channel(@topic), :stop)
      assert_push "unavailable", %{"reason" => "exos_unavailable"}, 2_000
      assert_push event, payload, 5_000
      assert {"upsert", %{"complete" => true, "sequence" => 3} = view} = {event, payload}
      assert stages(view["executions"]) == [{"b", "succeeded"}]
      refute_push _, _, 50
      assert length(joins()) == 3
      assert_nothing_submitted()
    end

    test "during a refresh: what was read before it is not shown", ctx do
      switch!(ctx, "exos")
      configure(refresh_ms: 100)
      commit(1, "a", "running")
      commit(2, "b", "running")

      # The first snapshot is answered as usual. The topic is lost while the
      # refresh is read, whose answer still has `a`.
      Hub.answered([
        fn -> :ok end,
        fn ->
          Hub.forget("a")
          send(Hub.channel(@topic), :stop)
          Process.sleep(100)
        end
      ])

      {_, _} = join!(agent!(ctx, "claude"))
      assert_push "upsert", %{"complete" => true, "sequence" => 2}, 2_000
      assert_push "unavailable", %{"reason" => "exos_unavailable"}, 2_000
      assert_push event, payload, 5_000
      assert {"upsert", %{"complete" => true, "executions" => shown}} = {event, payload}
      assert stages(shown) == [{"b", "running"}]
      assert_nothing_submitted()
    end
  end

  describe "access" do
    test "on the direct route the topic does not exist and nothing is asked", ctx do
      token = agent!(ctx, "claude")
      assert refused(token, @topic) == "unmatched topic"
      assert refused(token, "activity:other") == "unmatched topic"
      assert refused(nil, @topic) == "unmatched topic"

      switch!(ctx, "exos")
      switch!(ctx, "direct")
      assert refused(agent!(ctx, "codex"), @topic) == "unmatched topic"
      assert requests() == []
      assert Observers.count(Activity) == 0
    end

    test "is refused without a token that may read, or for another target", ctx do
      switch!(ctx, "exos")
      assert refused(agent!(ctx, "claude"), "activity:other") == "unauthorized"
      assert refused(token!(ctx, "host", ["runtime.read"]), @topic) == "unauthorized"
      assert refused(nil, @topic) == "unauthorized"

      put_env(Macus.MCP.ExOS, [])
      assert refused(agent!(ctx, "claude"), @topic) == "unavailable"
      assert requests() == []
      assert Observers.count(Activity) == 0
    end

    # Each in its own test: after a change back to exOS the observer of a token
    # that is still valid rightly asks again within its grace period.
    test "ends with the route", ctx do
      ends(ctx, fn _token -> switch!(ctx, "direct") end)
    end

    test "ends before the owner's rollback, and does not come back", ctx do
      switch!(ctx, "exos")
      {_, socket} = join!(token!(ctx, "ci", ["incus.read"]))
      assert_push "upsert", %{"complete" => true}, 5_000
      closed = Process.monitor(socket.channel_pid)
      Process.unlink(socket.channel_pid)
      exos = Hub.channel(@topic)
      [observer] = observers()
      channels = :sys.get_state(observer).source_state.channels

      # It is asked to end at once, not after the time that requests have.
      put_env(Macus.Store.RouteGate, wait_ms: 3_600_000, grace_ms: 3_600_000)

      assert Macus.Store.RouteGate.change(ctx.state, ctx.uid, "direct") ==
               {:ok, %{count: 2, ended: 0}}

      refute Process.alive?(channels)
      assert_push "unavailable", %{"reason" => "exos_unavailable"}, 5_000
      # Then the token is asked for again, which has no access any more.
      assert_push "unavailable", %{"reason" => "not_permitted"}, 30_000
      assert_receive {:DOWN, ^closed, :process, _, :normal}, 5_000
      wait_until(fn -> not Process.alive?(exos) end)
    end

    test "ends with the token", ctx do
      ends(ctx, fn token ->
        {:ok, id, _} = Macus.Auth.Token.parse(token)
        {:ok, _, false} = run(ctx, fn -> BearerTokens.revoke(ctx.uid, id) end)
      end)
    end

    # Its time is over, and nothing has marked it as expired in the store.
    test "ends when the token expires", ctx do
      ends(ctx, fn token ->
        {:ok, id, _} = Macus.Auth.Token.parse(token)
        past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)

        run(ctx, fn ->
          record = Macus.Repo.get_by!(Macus.Store.BearerToken, token_id: id)
          Macus.Repo.update!(Ecto.Changeset.change(record, expires_at: past))
          assert record.current_state == "active"
        end)
      end)

      assert [%{current_state: "active"}] =
               run(ctx, fn -> Macus.Repo.all(Macus.Store.BearerToken) end)
    end

    # The token itself stays valid, and both changes happen between two checks.
    test "ends while exOS still has a grant that was withdrawn", ctx do
      token =
        ends(
          ctx,
          fn _token ->
            run(ctx, fn ->
              {:ok, _} = WorkloadRoutes.change(ctx.uid, "direct")
              {:ok, _} = WorkloadRoutes.change(ctx.uid, "exos")
            end)
          end,
          fn -> changing!(ctx, "claude") end,
          300
        )

      kill_observers()
      asked = length(requests())
      assert refused(token, @topic) == "unauthorized"
      assert length(requests()) == asked
      StoreFixtures.withdrawn!(ctx.state)
      assert {%{"pending" => true}, _} = join!(token)
    end

    test "is refused to every token of an agent until exOS confirmed a withdrawal", ctx do
      switch!(ctx, "exos")
      old = changing!(ctx, "claude")
      codex = agent!(ctx, "codex")
      new = agent!(ctx, "claude")
      # Connecting again keeps the earlier token until the owner completes it.
      {:ok, id, _} = Macus.Auth.Token.parse(new)
      {:ok, _, [_]} = run(ctx, fn -> AgentClients.complete(ctx.uid, "claude", id) end)

      assert {:error, _} = Bearer.verify(old)
      assert refused(new, @topic) == "unauthorized"
      assert requests() == []
      # Another agent is not affected.
      assert {%{"pending" => true}, _} = join!(codex)
      StoreFixtures.withdrawn!(ctx.state)
      assert {%{"pending" => true}, _} = join!(new)
    end

    test "is gone for every token after a rollback", ctx do
      uncounted = token!(ctx, "ci", ["incus.read"])

      run(ctx, fn ->
        Macus.Repo.query!("UPDATE bearer_tokens SET route_count = NULL WHERE principal = 'ci'")
      end)

      before = agent!(ctx, "before")
      switch!(ctx, "exos")
      through = changing!(ctx, "through")
      switch!(ctx, "direct")
      later = agent!(ctx, "later")

      for token <- [uncounted, before, through, later],
          do: assert(refused(token, @topic) == "unmatched topic")

      assert requests() == []
      assert Observers.count(Activity) == 0
    end

    test "takes no message from the client", ctx do
      switch!(ctx, "exos")
      {_, socket} = join!(agent!(ctx, "claude"))
      assert_push "upsert", %{"complete" => true}, 2_000
      ref = push(socket, "submit", %{})
      assert_reply ref, :error, %{reason: "not_allowed"}
    end
  end

  # Helpers

  defp join!(token) do
    {:ok, reply, socket} = subscribe_and_join(live(token), @topic, %{})
    {reply, socket}
  end

  # `fun` withdraws the access of a joined token, which `issue` makes.
  defp ends(ctx, fun, issue \\ nil, check_ms \\ 50) do
    switch!(ctx, "exos")
    configure(check_ms: check_ms)
    token = if issue, do: issue.(), else: token!(ctx, "ci", ["incus.read"])
    {_, socket} = join!(token)
    monitor = Process.monitor(socket.channel_pid)
    Process.unlink(socket.channel_pid)
    assert_push "upsert", %{"complete" => true}, 2_000
    exos = Process.monitor(Hub.channel(@topic))

    fun.(token)
    assert_push "unavailable", %{"reason" => "not_permitted"}, 2_000
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 2_000
    # The join at exOS ends too, and nothing is asked after that.
    assert_receive {:DOWN, ^exos, :process, _, _}, 5_000
    asked = length(requests())
    Process.sleep(300)
    assert length(requests()) == asked
    token
  end

  defp refused(token, topic) do
    {:error, %{reason: reason}} = subscribe_and_join(live(token), topic, %{})
    reason
  end

  defp live(nil),
    do: socket(MacusWeb.LiveSocket, nil, %{bearer: nil, certificate: %{fingerprint: "ab"}})

  defp live(token) do
    {:ok, bearer} = Bearer.verify(token)
    socket(MacusWeb.LiveSocket, nil, %{bearer: bearer, certificate: nil})
  end

  defp commit(sequence, id, stage, fields \\ %{}, principal \\ @claude) do
    fields = Map.merge(%{"execution_id" => id, "stage" => stage}, fields)
    Hub.publish(@topic, sequence, fields, principal)
  end

  # Commits without the push, as when exOS has not sent it before the cut.
  defp silently(fun) do
    channels = Agent.get_and_update(Hub, &{&1.channels, %{&1 | channels: %{}}})
    fun.()
    Agent.update(Hub, &%{&1 | channels: channels})
  end

  # The next pushes, each of which must report one transition.
  defp transitions(count) do
    for _ <- 1..count//1 do
      assert_push "upsert", payload, 2_000
      refute Map.has_key?(payload, "complete")
      assert %{"sequence" => sequence, "executions" => [execution]} = payload
      assert execution["sequence"] == sequence
      {sequence, execution["execution_id"], execution["stage"]}
    end
  end

  defp stages(list), do: for(e <- list, do: {e["execution_id"], e["stage"]})

  # The executions of one socket's pushes, up to the one named `last`.
  defp collect(join_ref, last, ids) do
    receive do
      %Phoenix.Socket.Message{join_ref: ^join_ref, event: "upsert", payload: payload} ->
        ids = ids ++ for(e <- payload["executions"], do: e["execution_id"])
        if last in ids, do: ids, else: collect(join_ref, last, ids)
    after
      2_000 -> flunk("#{last} did not arrive")
    end
  end

  defp logged(kind), do: for({^kind, entry} <- Hub.log(), do: entry)
  defp requests, do: logged(:request)
  # The snapshots and joins, latest first.
  defp reads,
    do: for({k, _} = entry when k in [:snapshot, :join] <- Enum.reverse(Hub.log()), do: entry)

  defp joins, do: for(%{"path" => "/" <> @topic <> cursor} <- logged(:join), do: cursor)

  # Only reads and upgrades reached exOS, each under an assertion used once.
  defp assert_nothing_submitted do
    assert Enum.uniq(requests()) -- [{"GET", "/executions"}, {"GET", "/socket/websocket"}] == []
    claims = logged(:snapshot) ++ logged(:join)
    assert Enum.uniq(Enum.map(claims, & &1["scopes"])) == [["executions.read"]]
    assert claims == Enum.uniq_by(claims, & &1["id"])
  end

  defp agent!(ctx, name) do
    {:ok, token, _} = run(ctx, fn -> AgentClients.add(ctx.uid, name, false) end)
    token
  end

  # An agent whose changes the owner agreed to, and exOS has in force.
  defp changing!(ctx, name) do
    StoreFixtures.agreed!(ctx.state, ctx.uid, name)
    {:ok, token, _} = run(ctx, fn -> AgentClients.add(ctx.uid, name, true) end)
    token
  end

  defp token!(ctx, principal, scopes) do
    {:ok, token, _} = run(ctx, fn -> BearerTokens.issue(ctx.uid, principal, scopes) end)
    token
  end

  defp switch!(ctx, route),
    do: run(ctx, fn -> {:ok, _} = WorkloadRoutes.change(ctx.uid, route) end)

  defp run(ctx, fun), do: Store.run(ctx.state, fun)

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

  defp kill_observers do
    for pid <- observers() do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  defp observers,
    do: Registry.select(Observers.Registry, [{{{Activity, :_}, :"$1", :_}, [], [:"$1"]}])

  defp configure(settings),
    do: put_env(Activity, Keyword.merge([refresh_ms: 60_000, timing: @fast], settings))

  defp wait_until(check, attempts \\ 300) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("condition not met")
      true -> Process.sleep(10) && wait_until(check, attempts - 1)
    end
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:macus, key)
    Application.put_env(:macus, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:macus, key, value)
        :error -> Application.delete_env(:macus, key)
      end
    end)
  end
end
