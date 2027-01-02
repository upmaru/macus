defmodule Macus.Access.GrantsTest do
  # What the record of a grant follows when exOS has it in other projects.
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Macus.Access.{Agents, Grants, Members}
  alias Macus.{Configuration, Repo, Store}
  alias Macus.Store.{Actor, Event, WorkloadRoutes}
  alias Macus.TestSupport.StoreFixtures

  @agent "agent:claude"

  setup do
    root = Path.join(System.tmp_dir!(), "macus-grants-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "server"))
    for dir <- [root, Path.join(root, "server")], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    StoreFixtures.start!(state, uid)
    StoreFixtures.projects!(state, uid, ["agents", "builds", "new"])
    ctx = %{state: state, uid: uid}
    run(ctx, fn -> {:ok, _} = WorkloadRoutes.change(uid, "exos") end)
    ctx
  end

  test "the record gets what exOS has, in one event, and none without a difference", ctx do
    agreed!(ctx)
    assert %{projects: ["agents", "builds"]} = grant = changes(ctx)
    count = length(events(ctx, grant))
    assert see!(ctx, ["builds", "agents"]) == grant
    assert length(events(ctx, grant)) == count

    assert %{projects: ["builds", "closed"], current_state: "active"} =
             see!(ctx, ["closed", "builds"])

    assert events(ctx, grant) |> Enum.drop(count) == [{"see", "system:macus"}]
    assert see!(ctx, []).projects == []
    assert changes(ctx).current_state == "active"
    assert events(ctx, grant) |> Enum.drop(count + 1) == [{"see", "system:macus"}]
  end

  test "changes that exOS lost are asked for only when the owner agrees again", ctx do
    agreed!(ctx)
    %{id: id} = see!(ctx, ["agents"])
    assert %{id: ^id, projects: ["agents"], asked: []} = refreshed(ctx)

    # What exOS has never confirmed is asked for as before.
    StoreFixtures.access!(ctx.state, ctx.uid, "claude", ["new"])
    assert %{projects: ["agents"], asked: ["new"]} = refreshed(ctx)

    assert {:ok, :widened} = agree(ctx)
    assert %{id: ^id, projects: ["agents"], asked: ["new", "builds"]} = changes(ctx)
    assert {"widen", "macus-owner:" <> _} = ctx |> events(changes(ctx)) |> List.last()
  end

  test "an agreement that has every project stays as it is", ctx do
    agreed!(ctx)
    grant = changes(ctx)
    assert {:ok, :active} = agree(ctx)
    assert changes(ctx) == grant
  end

  # A connected agent with the agreement in two projects, as exOS confirmed it.
  defp agreed!(ctx) do
    StoreFixtures.had!(ctx.state, ctx.uid, "claude", ["agents", "builds"])
    {:ok, :requested} = agree(ctx)

    transaction(ctx, fn ->
      for %{current_state: "requested"} = grant <- Grants.open(),
          do: Grants.move!(grant, Actor.system(), "activate")

      for access <- Members.granting(), do: Members.confirm!(access)
    end)

    run(ctx, fn ->
      {:ok, _token, client} = Agents.add(ctx.uid, "claude", true, [])
      {:ok, _, _} = Agents.complete(ctx.uid, "claude", client.bearer_token.token_id)
    end)
  end

  defp agree(ctx), do: transaction(ctx, fn -> Grants.agree!(ctx.uid, @agent) end)

  defp see!(ctx, projects),
    do: transaction(ctx, fn -> Grants.see!(changes(), projects) end)

  defp refreshed(ctx) do
    transaction(ctx, fn -> Grants.refresh!(Actor.owner(ctx.uid), DateTime.utc_now()) end)
    changes(ctx)
  end

  defp changes(ctx), do: run(ctx, &changes/0)
  defp changes, do: Enum.find(Grants.open(), &(&1.access == "changes"))

  defp events(ctx, grant) do
    run(ctx, fn ->
      Repo.all(
        from e in Event.of(grant),
          join: a in assoc(e, :actor),
          order_by: e.id,
          select: {e.name, a.key}
      )
    end)
  end

  defp transaction(ctx, fun) do
    {:ok, result} = run(ctx, fn -> Repo.transaction(fun) end)
    result
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
