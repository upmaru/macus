defmodule Macus.Store.WorkloadRoutesTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}

  alias Macus.Store.{
    Actor,
    AgentClients,
    AgentProjects,
    BearerTokens,
    Governed,
    Migrations,
    Migrator,
    WorkloadRoute,
    WorkloadRoutes
  }

  alias Macus.TestSupport.StoreFixtures

  @log 20_261_227_000_001
  @governed 20_261_227_000_002

  setup do
    root = Path.join(System.tmp_dir!(), "macus-routes-#{System.unique_integer([:positive])}")
    gateway = Path.join([root, "state", "server"])
    File.mkdir_p!(gateway)
    for dir <- [root, Path.dirname(gateway), gateway], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(Path.dirname(gateway))
    %{state: state, uid: File.lstat!(gateway).uid}
  end

  test "each change is counted and the last one is the route", ctx do
    StoreFixtures.start!(ctx.state, ctx.uid)
    StoreFixtures.projects!(ctx.state, ctx.uid)

    run(ctx, fn ->
      assert {WorkloadRoutes.current(), WorkloadRoutes.count()} == {"direct", 0}
      assert WorkloadRoutes.change(ctx.uid, "direct") == {:error, :unchanged}
      assert WorkloadRoutes.change(ctx.uid, "exos") == {:ok, 1}
      assert WorkloadRoutes.change(ctx.uid, "exos") == {:error, :unchanged}
      assert WorkloadRoutes.change(ctx.uid, "direct") == {:ok, 2}
      assert {WorkloadRoutes.current(), WorkloadRoutes.count()} == {"direct", 2}
      assert WorkloadRoutes.change(ctx.uid + 1, "exos") == {:error, :no_owner_actor}
    end)
  end

  test "the graph is a switch and a rollback, governed with the lock" do
    assert Governed.graph(WorkloadRoute.Transitions) == [
             {"direct", "exos", "switch"},
             {"exos", "direct", "roll_back"}
           ]

    assert [%{governs: :current_state, lock: :lock_version}] = WorkloadRoute.governors()
  end

  test "each change writes one event as the owner, a refused one none", ctx do
    StoreFixtures.start!(ctx.state, ctx.uid)
    StoreFixtures.projects!(ctx.state, ctx.uid)

    run(ctx, fn ->
      assert history() == []
      assert {:error, :unchanged} = WorkloadRoutes.change(ctx.uid, "direct")
      assert {:error, :no_owner_actor} = WorkloadRoutes.change(ctx.uid + 1, "exos")
      assert {Repo.all(WorkloadRoute), history()} == {[], []}

      {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos")
      {:ok, 2} = WorkloadRoutes.change(ctx.uid, "direct")
      {:error, :unchanged} = WorkloadRoutes.change(ctx.uid, "direct")

      owner = Macus.Auth.owner_key(ctx.uid)

      assert history() == [
               {"create", owner, nil, "direct"},
               {"switch", owner, "direct", "exos"},
               {"roll_back", owner, "exos", "direct"}
             ]
    end)
  end

  test "only a transition raises the count, and nothing lowers it", ctx do
    StoreFixtures.start!(ctx.state, ctx.uid)
    StoreFixtures.projects!(ctx.state, ctx.uid)

    run(ctx, fn ->
      {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos")
      [record] = Repo.all(WorkloadRoute)
      owner = Actor.owner(ctx.uid)

      # An ordinary update, and a transition to the state the route has.
      Repo.update!(Ecto.Changeset.change(record, updated_at: DateTime.utc_now()))
      assert Governed.transition(record, owner, "switch") == {:error, :invalid_transition}
      assert {WorkloadRoutes.count(), length(history())} == {1, 2}

      for {statement, message} <- [
            {"DELETE FROM workload_routes", ~r/workload_routes refuses DELETE/},
            {"UPDATE workload_routes SET lock_version = 0", ~r/counts every change once/},
            {"UPDATE workload_routes SET lock_version = 2", ~r/counts every change once/},
            {"UPDATE workload_routes SET current_state = 'direct'", ~r/counts every change once/},
            {"DELETE FROM workload_route_events", ~r/workload_route_events refuses DELETE/},
            {"UPDATE workload_route_events SET name = 'x'",
             ~r/workload_route_events refuses UPDATE/}
          ] do
        assert_raise Exqlite.Error, message, fn -> Repo.query!(statement) end
      end

      assert {WorkloadRoutes.current(), WorkloadRoutes.count()} == {"exos", 1}
    end)
  end

  test "of concurrent first changes to one route, one is made and counted", ctx do
    StoreFixtures.start!(ctx.state, ctx.uid)
    StoreFixtures.projects!(ctx.state, ctx.uid)
    results = at_once(ctx, fn -> WorkloadRoutes.change(ctx.uid, "exos") end)

    assert Enum.sort(results) == List.duplicate({:error, :unchanged}, 7) ++ [{:ok, 1}]

    run(ctx, fn ->
      assert [%WorkloadRoute{current_state: "exos", lock_version: 1}] = Repo.all(WorkloadRoute)
      assert Enum.map(history(), &elem(&1, 0)) == ["create", "switch"]
    end)
  end

  test "of concurrent transitions from one state, one commits with its event", ctx do
    StoreFixtures.start!(ctx.state, ctx.uid)
    StoreFixtures.projects!(ctx.state, ctx.uid)

    {record, owner} =
      run(ctx, fn ->
        {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos")
        {Repo.one!(WorkloadRoute), Actor.owner(ctx.uid)}
      end)

    results = at_once(ctx, fn -> Governed.transition(record, owner, "roll_back") end)

    assert Enum.count(results, &match?({:ok, %{lock_version: 2}}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :state_changed})) == 7

    run(ctx, fn ->
      assert {WorkloadRoutes.current(), WorkloadRoutes.count()} == {"direct", 2}
      assert Enum.map(history(), &elem(&1, 0)) == ["create", "switch", "roll_back"]
    end)
  end

  test "no change gives a token more than it had, a second switch included", ctx do
    StoreFixtures.start!(ctx.state, ctx.uid)
    StoreFixtures.projects!(ctx.state, ctx.uid)

    run(ctx, fn ->
      first = agent!(ctx, "first")
      assert access(first) == :none

      assert WorkloadRoutes.change(ctx.uid, "exos") == {:ok, 1}
      second = agent!(ctx, "second")
      assert {access(first), access(second)} == {:look_only, :changes}

      assert WorkloadRoutes.change(ctx.uid, "direct") == {:ok, 2}
      third = agent!(ctx, "third")
      assert Enum.map([first, second, third], &access/1) == [:none, :none, :none]

      assert WorkloadRoutes.change(ctx.uid, "exos") == {:ok, 3}
      # exOS still has what the owner agreed to for the second.
      assert Enum.map([first, second, third], &access/1) == [:look_only, :none, :look_only]
      StoreFixtures.withdrawn!(ctx.state)
      assert Enum.map([first, second, third], &access/1) == [:look_only, :look_only, :look_only]
      assert access(agent!(ctx, "second")) == :changes
    end)
  end

  test "changes need the token's client to be active", ctx do
    StoreFixtures.start!(ctx.state, ctx.uid)
    StoreFixtures.projects!(ctx.state, ctx.uid)

    run(ctx, fn ->
      assert {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos")
      id = agent!(ctx, "claude")
      assert access(id) == :changes
      # Macus revokes the token with its client, so only a write past it does this.
      Repo.query!("UPDATE agent_clients SET current_state = 'removed'")
      assert access(id) == :look_only
    end)
  end

  test "tokens of an upgraded store count as issued before the first switch", ctx do
    before = Enum.reject(Migrations.all(), fn {version, _} -> version >= @log end)
    store = StoreFixtures.start!(ctx.state, ctx.uid, migrations: before)
    now = DateTime.utc_now()
    id = "0123456789abcdef"

    run(ctx, fn ->
      # As the version before stored them.
      Repo.query!(
        """
        INSERT INTO bearer_tokens (id, token_id, verifier, principal, scopes, created_at,
          expires_at, current_state, lock_version, inserted_at, updated_at)
        VALUES (1, ?, ?, 'agent:claude', ?, ?, ?, 'active', 0, ?, ?)
        """,
        [id, String.duplicate("a", 64), Jason.encode!(AgentClients.scopes(true))] ++
          [now, DateTime.add(now, 86_400), now, now]
      )

      Repo.query!(
        """
        INSERT INTO agent_clients (name, allow_changes, bearer_token_id, current_state,
          lock_version, inserted_at, updated_at)
        VALUES ('claude', 1, 1, 'active', 0, ?, ?)
        """,
        [now, now]
      )

      assert {:ok, %{applied: [@log, @governed | _later]}} =
               Migrator.migrate(%{store | migrations: Migrations.all()}, now)

      assert BearerTokens.get(id).route_count == nil
      assert {:ok, ["agents"]} = AgentProjects.set(ctx.uid, ["agents"])
      assert {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos")
      assert access(id) == :look_only
    end)
  end

  test "a store with the earlier log and no change opens on the direct route", ctx do
    store = StoreFixtures.start!(ctx.state, ctx.uid, migrations: before_governed())

    run(ctx, fn ->
      assert {:ok, %{applied: [@governed | _later]}} = migrate(store)
      assert {WorkloadRoutes.current(), WorkloadRoutes.count()} == {"direct", 0}
      assert {Repo.all(WorkloadRoute), history()} == {[], []}
      assert {:ok, ["agents"]} = AgentProjects.set(ctx.uid, ["agents"])
      assert WorkloadRoutes.change(ctx.uid, "exos") == {:ok, 1}
    end)
  end

  test "a store with changes in the earlier log is refused and left as it was", ctx do
    store = StoreFixtures.start!(ctx.state, ctx.uid, migrations: before_governed())

    run(ctx, fn ->
      Repo.query!(
        "INSERT INTO workload_routes (route, actor_id, inserted_at) VALUES ('exos', ?, ?)",
        [Actor.owner(ctx.uid).id, DateTime.utc_now()]
      )

      before = contents()
      assert {:error, {:migration_failed, @governed, message}} = migrate(store)
      assert message =~ "workload_routes already holds route changes (1)"
      assert contents() == before
    end)
  end

  test "the count is no part of what Macus prints or returns about a token", ctx do
    StoreFixtures.start!(ctx.state, ctx.uid)
    StoreFixtures.projects!(ctx.state, ctx.uid)

    run(ctx, fn ->
      id = agent!(ctx, "claude")
      assert BearerTokens.get(id).route_count == 0
      [client] = AgentClients.list()

      for record <- [BearerTokens.to_map(BearerTokens.get(id)), AgentClients.to_map(client)],
          do: refute(inspect(record) =~ "route")
    end)
  end

  defp agent!(ctx, name) do
    if WorkloadRoutes.current() == "exos", do: StoreFixtures.agreed!(ctx.state, ctx.uid, name)
    {:ok, _token, client} = AgentClients.add(ctx.uid, name, true)
    client.bearer_token.token_id
  end

  defp access(id) do
    with {:ok, _principal, access} <- WorkloadRoutes.access(id, DateTime.utc_now()), do: access
  end

  defp before_governed, do: Enum.reject(Migrations.all(), fn {v, _} -> v >= @governed end)

  defp migrate(store),
    do: Migrator.migrate(%{store | migrations: Migrations.all()}, DateTime.utc_now())

  # The schema, the applied migrations and the earlier log.
  defp contents do
    for query <- [
          "SELECT name, sql FROM sqlite_master ORDER BY name",
          "SELECT version FROM schema_migrations ORDER BY version",
          "SELECT * FROM workload_routes"
        ],
        do: Repo.query!(query).rows
  end

  # The events as {name, actor, from, to}, oldest first.
  defp history do
    for event <- Repo.all(from e in WorkloadRoute.Event, order_by: e.id, preload: :actor) do
      assert %{"current_state" => %{"from" => from, "to" => to}} = event.metadata.changes
      assert event.metadata.parameters == %{}
      {event.name, event.actor.key, from, to}
    end
  end

  # Runs `fun` in eight processes that start together.
  defp at_once(ctx, fun) do
    parent = self()

    tasks =
      for _ <- 1..8 do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :go -> run(ctx, fun)
          end
        end)
      end

    for %Task{pid: pid} <- tasks, do: assert_receive({:ready, ^pid})
    for %Task{pid: pid} <- tasks, do: send(pid, :go)
    Task.await_many(tasks, 10_000)
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
