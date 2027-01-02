defmodule Macus.ExOS.OwnProjectsTest do
  # Agents with different projects, through every path that writes a grant.
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Access.{Agents, Grant, Grants, Member, Project, Projects}
  alias Macus.ExOS.{Client, Key, OwnerGrants, OwnerGrantsDelivery, Policy}
  alias Macus.Store.{BearerTokens, Event, OwnerGrant, WorkloadRoutes}
  alias Macus.TestSupport.{ExOSPolicy, ExOSRouter, StoreFixtures}

  @reads ~w(incus_instance_get incus_instance_list incus_instance_state_get)
  @create "incus_instance_create"

  setup do
    root = Path.join(System.tmp_dir!(), "mxo-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    StoreFixtures.start!(state, uid)
    # The baseline of the fixture has only the first two.
    StoreFixtures.projects!(state, uid, ["agents", "builds", "later"])
    {:ok, key} = Key.create(state, uid)
    names = [gateway: "macus", audience: "vz", target: "vz-1", domain: "macus.internal"]
    {:ok, client} = Client.new(state, uid, [key: key] ++ names)

    seed = %{
      "version" => 1,
      "host_id" => "vz",
      "domain" => "macus.internal",
      "targets" => ["vz", "vz-1"],
      "gateways" => [%{"id" => "macus", "keys" => [Key.seed_entry(key)]}]
    }

    policy = start_supervised!({ExOSPolicy, []})
    ctx = %{state: state, uid: uid, client: client, seed: seed, policy: policy}
    up!(ctx)

    access!(ctx)

    # Both are connected before the switch, with one project each.
    for {name, project} <- [{"claude", "agents"}, {"codex", "builds"}] do
      connect!(ctx, name, true)
      admit!(ctx, name, project)
    end

    switch!(ctx, "exos")
    settled!(ctx)
    ctx
  end

  def client(client), do: {:ok, client}

  describe "each agent has its own projects and none of the other's" do
    test "after the switch, and when it is connected again", ctx do
      own!(ctx, %{"claude" => {:look, ["agents"]}, "codex" => {:look, ["builds"]}})
      other = entries(ctx, "codex")
      connect!(ctx, "claude", false)
      settled!(ctx)
      own!(ctx, %{"claude" => {:look, ["agents"]}, "codex" => {:look, ["builds"]}})
      assert entries(ctx, "codex") == other
    end

    test "with a new token with more, the same and less access", ctx do
      other = entries(ctx, "codex")
      connect!(ctx, "claude", true)
      own!(ctx, %{"claude" => {:changes, ["agents"]}, "codex" => {:look, ["builds"]}})
      assert entries(ctx, "codex") == other

      sent = sent(ctx)
      connect!(ctx, "claude", true)
      settled!(ctx)
      assert sent(ctx) == sent
      own!(ctx, %{"claude" => {:changes, ["agents"]}, "codex" => {:look, ["builds"]}})

      connect!(ctx, "codex", true)
      connect!(ctx, "claude", false)
      settled!(ctx)
      own!(ctx, %{"claude" => {:look, ["agents"]}, "codex" => {:changes, ["builds"]}})
    end

    test "when its reads are written again after exOS lost its policy", ctx do
      for name <- ["claude", "codex"], do: connect!(ctx, name, true)
      forgotten!(ctx)
      own!(ctx, %{"claude" => {:look, ["agents"]}, "codex" => {:look, ["builds"]}})
      for name <- ["claude", "codex"], do: assert(shown(ctx, name)["agreement_needed"])

      connect!(ctx, "codex", true)
      own!(ctx, %{"claude" => {:look, ["agents"]}, "codex" => {:changes, ["builds"]}})
    end

    test "after a rollback and another switch", ctx do
      for name <- ["claude", "codex"], do: connect!(ctx, name, true)
      switch!(ctx, "direct")
      settled!(ctx)
      assert document(ctx)["grants"] == []
      switch!(ctx, "exos")
      settled!(ctx)
      own!(ctx, %{"claude" => {:look, ["agents"]}, "codex" => {:look, ["builds"]}})
      connect!(ctx, "claude", true)
      own!(ctx, %{"claude" => {:changes, ["agents"]}, "codex" => {:look, ["builds"]}})
    end

    test "and one without any has nothing at exOS", ctx do
      sent = sent(ctx)
      connect!(ctx, "third", false)
      settled!(ctx)
      assert {entries(ctx, "third"), sent(ctx)} == {[], sent}
      assert %{"projects" => [], "project_access" => []} = shown(ctx, "third")
    end
  end

  describe "another project" do
    setup ctx do
      connect!(ctx, "codex", true)
      %{token: connect!(ctx, "claude", true)}
    end

    test "is added while the earlier one works, without a new token", ctx do
      [before, other] = for name <- ["claude", "codex"], do: entries(ctx, name)
      sent = sent(ctx)

      earlier = pairs(["agents"], [@create | @reads])
      test = self()

      replace_router!(ctx, fn request ->
        before = {access(ctx, ctx.token), allowed(ctx, "claude")}
        answer = ExOSPolicy.handler(ctx.policy).(request)
        send(test, {request.method, before, access(ctx, ctx.token)})
        answer
      end)

      admit!(ctx, "claude", "builds")
      assert granting(ctx) == [{"claude", "builds"}]
      assert access(ctx, ctx.token) == :changes

      assert reach(ctx, "claude") == %{
               "agents" => {"working", "working"},
               "builds" => {"waiting", "waiting"}
             }

      assert allowed(ctx, "claude") == earlier

      settled!(ctx)
      assert_received {"PUT", {:changes, ^earlier}, :changes}
      assert sent(ctx) == sent + 1
      assert access(ctx, ctx.token) == :changes

      own!(ctx, %{"claude" => {:changes, ["agents", "builds"]}, "codex" => {:changes, ["builds"]}})

      assert entries(ctx, "codex") == other
      assert granting(ctx) == []

      # The same entries, with one project more.
      assert Enum.sort(entries(ctx, "claude")) ==
               Enum.sort(Enum.map(before, &%{&1 | "namespaces" => ["agents", "builds"]}))

      owner = Macus.Auth.owner_key(ctx.uid)

      for access <- ["look", "changes"],
          do:
            assert(
              [{"activate", "system:macus"}, {"widen", ^owner} | _] = steps(ctx, "claude", access)
            )
    end

    test "waits for a baseline that has it, and only it waits", ctx do
      ExOSPolicy.set(ctx.policy, baseline: baseline(["agents"], & &1))
      before = document(ctx)
      # codex has the project already. It loses nothing by this, but exOS says so.
      remove!(ctx, "codex")
      settled!(ctx)
      admit!(ctx, "claude", "builds")
      assert settle(ctx) == {:error, {:refused, "policy_outside_baseline"}}
      assert access(ctx, ctx.token) == :changes

      assert reach(ctx, "claude") == %{
               "agents" => {"working", "working"},
               "builds" => {"refused", "refused"}
             }

      assert granting(ctx) == [{"claude", "builds"}]

      # The owner gets a token meanwhile, and closes nothing by that.
      again = connect!(ctx, "claude", true)
      assert access(ctx, again) == :changes

      # The next baseline has other limits. What was agreed to stays byte for byte.
      wider = &put_in(&1, [Access.at(1), "limits", "cpu"], 4)
      ExOSPolicy.set(ctx.policy, baseline: baseline(["agents", "builds"], wider))
      settled!(ctx)
      own!(ctx, %{"claude" => {:changes, ["agents", "builds"]}})
      changes = for %{"id" => "macus:changes:" <> _} = entry <- entries(ctx, "claude"), do: entry
      [old] = for %{"id" => "macus:changes:claude:" <> _} = entry <- before["grants"], do: entry
      assert [^old, new] = changes
      assert {new["namespaces"], new["limits"]["cpu"]} == {["builds"], 4}
      assert new["id"] != old["id"]
      assert String.starts_with?(new["id"], "macus:changes:claude:")
    end

    test "does not wait for one that the baseline does not have", ctx do
      for name <- ["later", "builds"], do: admit!(ctx, "claude", name)
      assert settle(ctx) == {:error, {:refused, "policy_outside_baseline"}}
      assert access(ctx, ctx.token) == :changes
      works = {"working", "working"}

      assert reach(ctx, "claude") ==
               %{"agents" => works, "builds" => works, "later" => {"refused", "refused"}}

      assert granting(ctx) == [{"claude", "later"}]
    end

    test "is not the agent's as long as exOS has it only for its reads", ctx do
      reads = fn grants ->
        for %{"operations" => operations} = grant <- grants,
            do: if(@create in operations, do: %{grant | "namespaces" => ["agents"]}, else: grant)
      end

      ExOSPolicy.set(ctx.policy, baseline: baseline(["agents", "builds"], reads))
      remove!(ctx, "codex")
      settled!(ctx)
      admit!(ctx, "claude", "builds")
      assert settle(ctx) == {:error, {:refused, "policy_outside_baseline"}}

      assert reach(ctx, "claude") == %{
               "agents" => {"working", "working"},
               "builds" => {"working", "refused"}
             }

      assert granting(ctx) == [{"claude", "builds"}]
    end

    test "is in the entry that Macus wrote, and never in one of the owner", ctx do
      [entry] =
        for %{"id" => "macus:changes:" <> _} = entry <- entries(ctx, "claude"), do: entry

      mine = Map.put(entry, "id", "mine")
      grants = [mine | document(ctx)["grants"]]
      document = OwnerGrants.document(%{document: document(ctx)}, grants, 2_000_000_000, "vz")
      used = {2_000_000_000, ExOSPolicy.digest(document)}
      ExOSPolicy.set(ctx.policy, current: document, used: used)

      admit!(ctx, "claude", "builds")
      settled!(ctx)
      own!(ctx, %{"claude" => {:changes, ["agents", "builds"]}})
      assert mine in document(ctx)["grants"]
    end

    test "is asked for with the next token too, and exOS is not needed for that one", ctx do
      down!(ctx)
      admit!(ctx, "claude", "builds")
      again = connect!(ctx, "claude", true)
      assert access(ctx, again) == :changes
      up!(ctx)
      assert allowed(ctx, "claude") == pairs(["agents"], [@create | @reads])

      # This time without a comparison in between.
      connect!(ctx, "claude", true)

      own!(ctx, %{"claude" => {:changes, ["agents", "builds"]}, "codex" => {:changes, ["builds"]}})
    end

    test "that is taken back before exOS answered is not over until exOS says so", ctx do
      %{revision: revision} = admit!(ctx, "claude", "builds")
      lost!(ctx)
      assert {@create, "builds"} in allowed(ctx, "claude")
      dismiss!(ctx, "claude", {"builds", revision})
      assert access(ctx, ctx.token) == :none
      assert run(ctx, &Grants.closing/0) == []
      assert shown(ctx, "claude")["withdrawal_outstanding"]
      settled!(ctx)
      assert access(ctx, ctx.token) == :changes
      own!(ctx, %{"claude" => {:changes, ["agents"]}, "codex" => {:changes, ["builds"]}})
      assert ended(ctx, "claude") == [document(ctx)["revision"]]
    end

    test "is not asked for by an agreement that is still being made", ctx do
      connect!(ctx, "third", false)
      admit!(ctx, "third", "agents")
      settled!(ctx)
      test = self()

      replace_router!(ctx, fn request ->
        # The owner gives the project while exOS decides about the agreement.
        if request.method == "PUT" and allowed(ctx, "third") == pairs(["agents"], @reads),
          do: send(test, admit!(ctx, "third", "builds"))

        ExOSPolicy.handler(ctx.policy).(request)
      end)

      connect!(ctx, "third", true)
      assert_received %Project{}
      settled!(ctx)

      own!(ctx, %{"third" => {:changes, ["agents", "builds"]}, "claude" => {:changes, ["agents"]}})
    end
  end

  test "an agreement without a project needs no exOS, and the first project makes the grant",
       ctx do
    down!(ctx)
    token = connect!(ctx, "third", true)
    assert access(ctx, token) == :changes

    assert %{"allow_changes" => true, "agreement_needed" => false, "projects" => []} =
             shown(ctx, "third")

    up!(ctx)
    settled!(ctx)
    assert entries(ctx, "third") == []
    # exOS losing its policy takes nothing from it, because it has nothing there.
    forgotten!(ctx)
    assert access(ctx, token) == :changes

    admit!(ctx, "third", "builds")
    settled!(ctx)
    assert access(ctx, token) == :changes

    own!(ctx, %{
      "third" => {:changes, ["builds"]},
      "claude" => {:look, ["agents"]},
      "codex" => {:look, ["builds"]}
    })
  end

  test "an agent that is removed and added again has none", ctx do
    connect!(ctx, "claude", true)
    down!(ctx)
    remove!(ctx, "claude")
    token = connect!(ctx, "claude", false)
    # Also not while exOS still has the earlier access, and the owner cannot give one yet.
    assert %{"projects" => [], "withdrawal_outstanding" => true} = shown(ctx, "claude")
    assert access(ctx, token) == :none
    {id, revision} = project(ctx, "agents")

    assert run(ctx, fn -> Projects.admit(ctx.uid, {id, revision}, "agent:claude") end) ==
             {:error, :access_ending}

    # The next document gets no answer, and a later one is confirmed.
    up!(ctx)
    lost!(ctx)
    first = document(ctx)["revision"]
    connect!(ctx, "codex", true)
    settled!(ctx)
    assert entries(ctx, "claude") == []
    assert [revision] = ended(ctx, "claude")
    assert revision in [first, document(ctx)["revision"]]
    assert revision > hd(before_last(ctx))
    assert access(ctx, token) == :look_only

    admit!(ctx, "claude", "agents")
    settled!(ctx)
    own!(ctx, %{"claude" => {:look, ["agents"]}, "codex" => {:changes, ["builds"]}})
  end

  test "an agent gets one project and loses another in the same document", ctx do
    connect!(ctx, "codex", true)
    settled!(ctx)
    down!(ctx)

    # Of the other's projects it does not even say that nobody knows.
    unknown =
      run(ctx, fn -> OwnerGrantsDelivery.view({__MODULE__, :client, [ctx.client]}).reach end)

    assert run(ctx, fn -> unknown.("agent:claude", "look") end) == %{"agents" => "unknown"}

    before = sent(ctx)

    for {name, old, new} <- [{"claude", "agents", "builds"}, {"codex", "builds", "agents"}] do
      admit!(ctx, name, new)
      {_id, revision} = project(ctx, old)
      dismiss!(ctx, name, {old, revision})
    end

    up!(ctx)
    settled!(ctx)
    assert sent(ctx) == before + 1
    own!(ctx, %{"claude" => {:look, ["builds"]}, "codex" => {:changes, ["agents"]}})
  end

  test "an agent whose token ended gets nothing at exOS, and has the project later", ctx do
    id = connect!(ctx, "third", false)
    run(ctx, fn -> {:ok, _, _} = BearerTokens.revoke(ctx.uid, id) end)
    admit!(ctx, "third", "agents")
    connect!(ctx, "codex", true)
    settled!(ctx)
    assert entries(ctx, "third") == []
    assert granting(ctx) == [{"third", "agents"}]
    connect!(ctx, "third", false)
    settled!(ctx)
    assert granting(ctx) == []
    own!(ctx, %{"third" => {:look, ["agents"]}})
  end

  test "an agent that is taken out leaves the others in the project", ctx do
    connect!(ctx, "codex", true)
    %{revision: revision} = admit!(ctx, "claude", "builds")
    settled!(ctx)
    other = entries(ctx, "codex")
    dismiss!(ctx, "claude", {"builds", revision})
    # The owner closed nothing, and only this agent waits.
    assert run(ctx, &Grants.closing/0) == []

    assert run(ctx, fn ->
             Enum.map(["claude", "codex"], &Grants.outstanding?("agent:" <> &1))
           end) == [true, false]

    settled!(ctx)
    own!(ctx, %{"claude" => {:look, ["agents"]}, "codex" => {:changes, ["builds"]}})
    assert entries(ctx, "codex") == other
  end

  test "an owner's own entry loses the agent that is taken out, and the others keep it", ctx do
    %{revision: revision} = admit!(ctx, "claude", "builds")
    settled!(ctx)

    own = fn id, names, projects ->
      %{
        "id" => id,
        "approval" => "restricted",
        "principals" => names,
        "targets" => ["vz-1"],
        "operations" => @reads,
        "namespaces" => projects
      }
    end

    both = ["agent:claude", "agent:codex"]

    mine = [
      own.("both", both, ["agents", "builds"]),
      own.("one", ["agent:claude"], ["agents", "builds"])
    ]

    document =
      OwnerGrants.document(
        %{document: document(ctx)},
        document(ctx)["grants"] ++ mine,
        2_000_000_000,
        "vz"
      )

    ExOSPolicy.set(ctx.policy,
      current: document,
      used: {2_000_000_000, ExOSPolicy.digest(document)}
    )

    dismiss!(ctx, "claude", {"builds", revision})
    settled!(ctx)
    left = for %{"id" => id} = entry <- document(ctx)["grants"], id in ["both", "one"], do: entry

    assert left == [
             own.("both", ["agent:codex"], ["agents", "builds"]),
             own.("one", ["agent:claude"], ["agents"])
           ]

    # Closed for all, it goes from the entry itself.
    run(ctx, fn -> {:ok, _} = Projects.set(ctx.uid, ["agents"]) end)
    settled!(ctx)
    left = for %{"id" => id} = entry <- document(ctx)["grants"], id in ["both", "one"], do: entry
    assert [%{"id" => "one"} | _] = Enum.reverse(left)
    refute Enum.any?(left, &("builds" in &1["namespaces"]))
  end

  test "what exOS has for a project that an agent does not have goes at once", ctx do
    # As a store of the release before has it: every agent in every project.
    run(ctx, fn ->
      for grant <- Repo.all(Grant),
          do: Repo.update!(Ecto.Changeset.change(grant, projects: ["agents", "builds"]))
    end)

    wide =
      update_in(document(ctx)["grants"], fn grants ->
        Enum.map(grants, &%{&1 | "namespaces" => ["agents", "builds"]})
      end)

    ExOSPolicy.set(ctx.policy, current: wide, used: {wide["revision"], ExOSPolicy.digest(wide)})
    assert run(ctx, &Grants.beyond?/0)
    settled!(ctx)
    refute run(ctx, &Grants.beyond?/0)
    own!(ctx, %{"claude" => {:look, ["agents"]}, "codex" => {:look, ["builds"]}})
  end

  # What exOS allows, what the store has and what the owner sees are the same.
  defp own!(ctx, agents) do
    for {name, {access, projects}} <- agents do
      operations = if access == :changes, do: [@create | @reads], else: @reads
      assert {name, allowed(ctx, name)} == {name, pairs(projects, operations)}

      grants =
        run(ctx, fn ->
          Repo.all(
            from g in Grant,
              where: g.principal == ^("agent:" <> name) and g.current_state == "active"
          )
        end)

      assert Enum.sort(Enum.map(grants, & &1.access)) ==
               if(access == :changes, do: ["changes", "look"], else: ["look"])

      assert Enum.all?(grants, &(Enum.sort(&1.projects) == projects and &1.asked == []))

      state = if access == :changes, do: {"working", "working"}, else: "working"
      assert shown(ctx, name)["projects"] == projects
      assert reach(ctx, name) == Map.new(projects, &{&1, state})
    end

    assert {:ok, _} = Policy.checked(document(ctx))
  end

  defp pairs(projects, operations), do: Enum.sort(for o <- operations, p <- projects, do: {o, p})
  defp allowed(ctx, name), do: ctx.policy |> ExOSPolicy.allowed("agent:" <> name) |> Enum.sort()
  defp document(ctx), do: ExOSPolicy.document(ctx.policy)

  defp sent(ctx),
    do: run(ctx, fn -> Repo.aggregate(from(g in OwnerGrant, where: g.from_macus), :count) end)

  # The revisions that Macus sent, but for the last one, newest first.
  defp before_last(ctx),
    do:
      run(ctx, fn ->
        Repo.all(
          from g in OwnerGrant, where: g.from_macus, order_by: [desc: g.id], select: g.revision
        )
      end)
      |> Enum.drop(2)

  defp entries(ctx, name),
    do:
      for(entry <- document(ctx)["grants"], ("agent:" <> name) in entry["principals"], do: entry)

  defp shown(ctx, name) do
    run(ctx, fn ->
      view = fn -> OwnerGrantsDelivery.view({__MODULE__, :client, [ctx.client]}) end
      {_route, rows} = Agents.listing(view)
      Enum.find(rows, &(&1["name"] == name))
    end)
  end

  defp reach(ctx, name) do
    for %{"project" => project, "look" => look, "create" => create} <-
          shown(ctx, name)["project_access"],
        into: %{},
        do: {project, if(create, do: {look, create}, else: look)}
  end

  defp granting(ctx) do
    run(ctx, fn ->
      Repo.all(
        from a in Member,
          join: p in assoc(a, :agent_project),
          where: a.current_state == "granting",
          select: {fragment("substr(?, 7)", a.principal), p.name}
      )
    end)
  end

  defp ended(ctx, name) do
    run(ctx, fn ->
      Repo.all(
        from a in Member,
          where: a.current_state == "ended" and a.principal == ^("agent:" <> name),
          select: a.ended_revision
      )
    end)
  end

  # Newest first.
  defp steps(ctx, name, access) do
    run(ctx, fn ->
      Repo.all(
        from e in Event.of(Grant),
          join: g in Grant,
          on: g.id == e.record_id,
          join: a in assoc(e, :actor),
          where: g.principal == ^("agent:" <> name) and g.access == ^access,
          order_by: [desc: e.id],
          select: {e.name, a.key}
      )
    end)
  end

  # With these projects, and the grants changed by `change`.
  defp baseline(projects, change) do
    base = ExOSPolicy.baseline()
    grants = Enum.map(base["grants"], &%{&1 | "namespaces" => projects})
    %{base | "grants" => change.(grants)}
  end

  # A new token, and the earlier one ends. As `macus mcp client add` does it.
  defp connect!(ctx, name, changes) do
    run(ctx, fn ->
      {:ok, _token, client} = OwnerGrantsDelivery.add(ctx.state, ctx.uid, name, changes, [])
      id = client.bearer_token.token_id
      {:ok, _, _} = Agents.complete(ctx.uid, name, id)
      id
    end)
  end

  defp remove!(ctx, name),
    do: run(ctx, fn -> {:ok, _} = Agents.remove(ctx.uid, name) end)

  defp project(ctx, name) do
    run(ctx, fn ->
      Repo.one!(
        from p in Project,
          where: p.name == ^name and p.current_state == "active",
          select: {p.id, p.revision}
      )
    end)
  end

  defp admit!(ctx, name, project) do
    seen = project(ctx, project)
    {:ok, project} = run(ctx, fn -> Projects.admit(ctx.uid, seen, "agent:" <> name) end)
    project
  end

  defp dismiss!(ctx, name, {project, revision}) do
    {id, ^revision} = project(ctx, project)

    {:ok, _} =
      run(ctx, fn -> Projects.dismiss(ctx.uid, {id, revision}, "agent:" <> name) end)
  end

  defp access(ctx, id) do
    with {:ok, _, access} <- run(ctx, fn -> WorkloadRoutes.access(id, DateTime.utc_now()) end),
         do: access
  end

  defp switch!(ctx, route),
    do: run(ctx, fn -> {:ok, _} = WorkloadRoutes.change(ctx.uid, route) end)

  defp settle(ctx) do
    OwnerGrantsDelivery.kick(ctx.state)

    [{pid, _}] =
      Registry.lookup(
        Store.registry(),
        {OwnerGrantsDelivery, Configuration.gateway_dir(ctx.state)}
      )

    :sys.get_state(pid).outcome
  end

  defp settled!(ctx) do
    assert settle(ctx) == :ok
    refute run(ctx, &Grants.unsettled?/0)
  end

  defp access!(ctx) do
    client = {__MODULE__, :client, [ctx.client]}
    opts = [state: ctx.state, uid: ctx.uid, client: client, interval_ms: 3_600_000]
    {OwnerGrantsDelivery, opts} |> start_supervised!() |> :sys.get_state()
  end

  # exOS has no policy any more. The server compares when it starts.
  defp forgotten!(ctx) do
    ExOSPolicy.set(ctx.policy, current: nil)
    :ok = stop_supervised(OwnerGrantsDelivery)
    assert %{outcome: :ok} = access!(ctx)
    settled!(ctx)
  end

  # exOS takes the next document, but neither its answer nor the read after it arrives.
  defp lost!(ctx) do
    replace_router!(ctx, fn request ->
      answer = ExOSPolicy.handler(ctx.policy).(request)
      if request.method == "PUT", do: ExOSPolicy.set(ctx.policy, get: :lost)
      answer
    end)

    ExOSPolicy.set(ctx.policy, put: :lost)
    assert {:error, {:unknown, _}} = settle(ctx)
    replace_router!(ctx, nil)
    ExOSPolicy.set(ctx.policy, put: :answered, get: :ok)
  end

  defp up!(ctx, handler \\ nil) do
    path = Configuration.exos_socket(ctx.state)
    File.rm(path)
    handler = handler || ExOSPolicy.handler(ctx.policy)
    start_supervised!({ExOSRouter, path: path, seed: ctx.seed, handler: handler})
  end

  defp down!(_ctx), do: :ok = stop_supervised(ExOSRouter)

  defp replace_router!(ctx, handler) do
    down!(ctx)
    up!(ctx, handler)
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
