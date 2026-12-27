defmodule Macus.Store.WorkloadRoutesTest do
  use ExUnit.Case, async: true

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Store.{AgentClients, BearerTokens, Migrations, Migrator, WorkloadRoutes}
  alias Macus.TestSupport.StoreFixtures

  @version 20_261_227_000_001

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

    run(ctx, fn ->
      assert {WorkloadRoutes.current(), WorkloadRoutes.count()} == {"direct", 0}
      assert WorkloadRoutes.change(ctx.uid, "direct") == {:error, :unchanged}
      assert WorkloadRoutes.change(ctx.uid, "exos") == {:ok, 1}
      assert WorkloadRoutes.change(ctx.uid, "exos") == {:error, :unchanged}
      assert WorkloadRoutes.change(ctx.uid, "direct") == {:ok, 2}
      assert {WorkloadRoutes.current(), WorkloadRoutes.count()} == {"direct", 2}
      assert WorkloadRoutes.change(ctx.uid + 1, "exos") == {:error, :no_owner_actor}

      # The count can never fall, so an old token never becomes current again.
      for statement <- [
            "DELETE FROM workload_routes",
            "UPDATE workload_routes SET route = 'exos'"
          ] do
        assert_raise Exqlite.Error, ~r/workload_routes refuses/, fn -> Repo.query!(statement) end
      end
    end)
  end

  test "no change gives a token more than it had, a second switch included", ctx do
    StoreFixtures.start!(ctx.state, ctx.uid)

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
      assert Enum.map([first, second, third], &access/1) == [:look_only, :look_only, :look_only]
      assert access(agent!(ctx, "second")) == :changes
    end)
  end

  test "changes need the token's client to be active", ctx do
    StoreFixtures.start!(ctx.state, ctx.uid)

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
    before = Enum.reject(Migrations.all(), fn {version, _} -> version >= @version end)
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

      assert {:ok, %{applied: [@version]}} =
               Migrator.migrate(%{store | migrations: Migrations.all()}, now)

      assert BearerTokens.get(id).route_count == nil
      assert {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos")
      assert access(id) == :look_only
    end)
  end

  test "the count is no part of what Macus prints or returns about a token", ctx do
    StoreFixtures.start!(ctx.state, ctx.uid)

    run(ctx, fn ->
      id = agent!(ctx, "claude")
      assert BearerTokens.get(id).route_count == 0
      [client] = AgentClients.list()

      for record <- [BearerTokens.to_map(BearerTokens.get(id)), AgentClients.to_map(client)],
          do: refute(inspect(record) =~ "route")
    end)
  end

  defp agent!(ctx, name) do
    {:ok, _token, client} = AgentClients.add(ctx.uid, name, true)
    client.bearer_token.token_id
  end

  defp access(id) do
    with {:ok, _principal, access} <- WorkloadRoutes.access(id, DateTime.utc_now()), do: access
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
