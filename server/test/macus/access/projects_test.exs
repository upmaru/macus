defmodule Macus.Access.ProjectsTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Access.{Project, Projects}
  alias Macus.Store.{Event, WorkloadRoutes}
  alias Macus.TestSupport.StoreFixtures

  setup do
    root = Path.join(System.tmp_dir!(), "macus-projects-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    StoreFixtures.start!(state, uid)
    %{state: state, uid: uid}
  end

  test "the owner names them before a switch, which needs them", ctx do
    run(ctx, fn ->
      assert Projects.list() == []
      assert WorkloadRoutes.change(ctx.uid, "exos") == {:error, :no_agent_projects}
      assert {WorkloadRoutes.current(), WorkloadRoutes.count()} == {"direct", 0}

      assert Projects.set(ctx.uid, ["builds", "agents"]) == {:ok, ["agents", "builds"]}
      assert Projects.set(ctx.uid, ["agents"]) == {:ok, ["agents"]}
      assert Projects.set(ctx.uid, ["agents"]) == {:ok, ["agents"]}

      owner = Macus.Auth.owner_key(ctx.uid)

      assert events() == [
               {"builds", "name", owner},
               {"agents", "name", owner},
               {"builds", "remove", owner}
             ]

      assert WorkloadRoutes.change(ctx.uid, "exos") == {:ok, 1}
      assert Projects.set(ctx.uid, ["builds"]) == {:error, :projects_in_use}
      assert Projects.list() == ["agents"]

      assert WorkloadRoutes.change(ctx.uid, "direct") == {:ok, 2}
      assert Projects.set(ctx.uid, ["builds"]) == {:ok, ["builds"]}
    end)
  end

  test "while agents use exOS the owner closes projects, also the last, and opens none", ctx do
    run(ctx, fn ->
      {:ok, _} = Projects.set(ctx.uid, ["agents", "builds", "tests"])
      {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos")
      before = events()

      # Also when others are closed by the same command.
      for names <- [["agents", "new"], ["new"], ["agents", "builds", "tests", "new"]] do
        assert Projects.set(ctx.uid, names) == {:error, :projects_in_use}
        assert {Projects.list(), events()} == {["agents", "builds", "tests"], before}
      end

      assert Projects.set(ctx.uid, ["builds", "agents"]) == {:ok, ["agents", "builds"]}
      assert Projects.set(ctx.uid, []) == {:ok, []}
      # A closed one is a new one.
      assert Projects.set(ctx.uid, ["agents"]) == {:error, :projects_in_use}

      owner = Macus.Auth.owner_key(ctx.uid)

      assert [{"tests", "remove", ^owner} | rest] = events() -- before
      assert Enum.sort(rest) == [{"agents", "remove", owner}, {"builds", "remove", owner}]

      assert WorkloadRoutes.change(ctx.uid, "direct") == {:ok, 2}
      assert Projects.set(ctx.uid, ["agents"]) == {:ok, ["agents"]}
      assert Projects.set(ctx.uid, []) == {:ok, []}
      assert WorkloadRoutes.change(ctx.uid, "exos") == {:error, :no_agent_projects}
    end)
  end

  test "only exact names are taken", ctx do
    run(ctx, fn ->
      for names <- [
            nil,
            "agents",
            ["*"],
            [""],
            ["a b"],
            ["-a"],
            ["agents\n"],
            [1],
            ["agents", "agents"],
            Enum.map(1..65, &"p#{&1}")
          ],
          do:
            assert({names, Projects.set(ctx.uid, names)} == {names, {:error, :invalid_projects}})

      assert Projects.set(ctx.uid + 1, ["agents"]) == {:error, :no_owner_actor}
      assert {Projects.list(), events()} == {[], []}
    end)
  end

  test "64 of them can be open", ctx do
    run(ctx, fn ->
      names = Enum.sort(Enum.map(1..64, &"p#{&1}"))
      assert Projects.set(ctx.uid, names) == {:ok, names}
    end)
  end

  defp events do
    Repo.all(
      from e in Event.of(Project),
        join: p in Project,
        on: p.id == e.record_id,
        join: a in assoc(e, :actor),
        order_by: e.id,
        select: {p.name, e.name, a.key}
    )
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
