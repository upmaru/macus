defmodule Macus.Access.ClosingTest do
  @moduledoc """
  Closing a project with both sides that confirm it: `AccessProgram` stands for
  the VM and `ExOSPolicy` for exOS. Neither is evidence for the real one.
  """

  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Macus.{Configuration, Incus, Repo, Store}
  alias Macus.Access.{Closing, Grant, Project, Projects}
  alias Macus.ExOS.{Client, Identity, Key, OwnerGrants, OwnerGrantsDelivery, SeedDelivery}
  alias Macus.Store.{Event, ExOSAccess, OwnerGrant, ProjectList, WorkloadRoutes}

  alias Macus.TestSupport.{
    AccessProgram,
    ExOSPolicy,
    ExOSRouter,
    HTTPFixture,
    StoreFixtures
  }

  @create "incus_instance_create"

  setup do
    root =
      Path.join("/private/tmp", "mc-close-#{System.pid()}-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(root, "server"))
    for path <- [root, Path.join(root, "server")], do: File.chmod!(path, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    uid = File.stat!(root).uid
    {:ok, state} = Configuration.new(root)
    {:ok, key} = Key.create(state, uid)
    StoreFixtures.start!(state, uid)
    StoreFixtures.projects!(state, uid, ["agents", "builds"])
    names = [gateway: "macus", audience: "vz", target: "vz-1", domain: "macus.internal"]
    {:ok, client} = Client.new(state, uid, [key: key] ++ names)

    seed = %{
      "version" => 1,
      "host_id" => "vz",
      "domain" => "macus.internal",
      "targets" => ["vz", "vz-1"],
      "gateways" => [%{"id" => "macus", "keys" => [Key.seed_entry(key)]}]
    }

    vm = start_supervised!(%{id: :vm, start: {AccessProgram, :start_link, [key]}})
    policy = start_supervised!({ExOSPolicy, []})
    ctx = %{state: state, uid: uid, vm: vm, policy: policy, client: client, seed: seed, key: key}
    exos!(ctx)
    Map.put(ctx, :daemon, daemon!(ctx))
  end

  def client(client), do: {:ok, client}
  def seed(key), do: {:ok, %{host_id: "host-1", gateway: "macus", keys: [key]}}

  describe "while agents use exOS, a project" do
    setup ctx do
      switch!(ctx, "exos")
      delivery = deliver!(ctx, ctx[:delivery_interval] || 50)
      agents = agents!(ctx)
      token = agent!(ctx, "claude")
      eventually(fn -> AccessProgram.covered(ctx.vm) == ["agents", "builds"] end)
      eventually(fn -> confirmed(ctx) == ["agents", "builds"] end)
      %{token: token, delivery: delivery, agents: agents}
    end

    test "is closed once both have confirmed it", ctx do
      assert change(ctx, ["agents"]) == done(["agents"], ["builds"])
      assert AccessProgram.covered(ctx.vm) == ["agents"]
      assert granted(ctx) == ["agents"]
      assert access(ctx) == :changes
      assert waiting(ctx) == []
      # Without a change nothing is said to be closed by it.
      assert change(ctx, ["agents"]) == done(["agents"], [])

      # Nothing but the policy and the list was sent, so nothing was stopped.
      assert exos_paths() == ["/policy", "/policy/owner-grants"]
      assert daemon_targets(ctx) == ["/exos/incus-access", "/runtime/status"]
    end

    test "is closed in the policy of the host, for the target of the agents", ctx do
      assert {ctx.client.audience, ctx.client.target} == {"vz", "vz-1"}
      before = length(exos_requests())
      assert change(ctx, ["agents"]) == done(["agents"], ["builds"])
      sent = Enum.drop(exos_requests(), before)
      assert "PUT" in Enum.map(sent, & &1.method)
      assert sent |> Enum.map(& &1.claims["target"]) |> Enum.uniq() == ["vz"]
      document = ExOSPolicy.document(ctx.policy)
      assert document["target"] == "vz"
      targets = for %{"targets" => names} <- OwnerGrants.grants(document), do: names
      assert Enum.uniq(targets) == [["vz-1"]]
    end

    test "is confirmed by Incus while exOS holds its answer back", ctx do
      hold_exos!(ctx)
      assert_waiting_for(ctx, "exos")
      assert AccessProgram.covered(ctx.vm) == ["agents"]
      assert {access(ctx), waiting(ctx)} == {:none, [{"builds", ["exos"]}]}

      # It keeps trying although nobody waits, and the next command says so.
      release_exos!(ctx)
      eventually(fn -> waiting(ctx) == [] end)
      assert access(ctx) == :changes
      assert granted(ctx) == ["agents"]
    end

    test "is not named as open by a command that waits while another one closes it", ctx do
      hold_exos!(ctx)
      first = Task.async(fn -> change(ctx, ["agents"], 1_000) end)
      eventually(fn -> waiting(ctx) == [{"builds", ["exos"]}] end)
      assert {:ok, %{projects: [], closed: []}} = change(ctx, [], 100)
      assert {:ok, %{projects: [], closed: [], closing: closing}} = Task.await(first)
      assert Enum.map(closing, & &1["project"]) == ["agents", "builds"]
    end

    test "is confirmed by exOS while the VM holds its answer back", ctx do
      test = self()

      ctx =
        replace_daemon!(ctx, fn request ->
          if request.method == "PUT" do
            send(test, {:held, self()})
            receive do: (:go -> :ok)
          end

          AccessProgram.answer(ctx.vm, request)
        end)

      assert_waiting_for(ctx, "incus")
      assert granted(ctx) == ["agents"]
      # exOS has it no more, so the agent works in the other project.
      assert access(ctx) == :changes
      assert AccessProgram.covered(ctx.vm) == ["agents", "builds"]

      assert_receive {:held, daemon}, 5_000
      send(daemon, :go)
      eventually(fn -> waiting(ctx) == [] end)
      assert AccessProgram.covered(ctx.vm) == ["agents"]
    end

    # The reply of exOS while Incus does not answer it: the number of the new
    # list, and the projects of the one before.
    test "is not closed as long as Incus still covers it", ctx do
      AccessProgram.change(ctx.vm, stalled: ["agents", "builds"])
      assert_waiting_for(ctx, "incus")
      assert granted(ctx) == ["agents"]
      eventually(fn -> AccessProgram.get(ctx.vm, :list)["revision"] == 2 end)

      {:ok, client} = Macus.Runtime.Client.new(ctx.state, ctx.uid)
      {:ok, %{body: body}} = Macus.Runtime.exos_incus_access(client, [])

      assert %{
               "state" => "refused",
               "reason" => "incus_unavailable",
               "revision" => 2,
               "projects" => ["agents", "builds"]
             } = Jason.decode!(body)

      # The VM keeps trying by itself, so the list is not sent again.
      reads = AccessProgram.get(ctx.vm, :reads)
      eventually(fn -> AccessProgram.get(ctx.vm, :reads) > reads end)
      assert :sys.get_state(ctx.delivery).outcome == :current
      assert for(list <- AccessProgram.sent(ctx.vm), do: list["revision"]) == [1, 2]
      assert waiting(ctx) == [{"builds", ["incus"]}]

      AccessProgram.change(ctx.vm, stalled: nil)
      eventually(fn -> waiting(ctx) == [] end)
      assert AccessProgram.covered(ctx.vm) == ["agents"]
      assert change(ctx, ["agents"]) == done(["agents"], [])
    end

    @tag delivery_interval: 3_600_000
    test "names both while neither has confirmed it, and later that it is closed", ctx do
      AccessProgram.available(ctx.vm, false)
      :ok = stop_supervised(ExOSRouter)
      assert change(ctx, ["agents"], 100) == left(["agents"], [], "builds", ["incus", "exos"])
      assert access(ctx) == :none

      # Finish both attempts before restoring the fixtures. Leave delivery to the
      # next command so that builds is still closing when that command starts.
      assert :sys.get_state(ctx.delivery).outcome == :not_ready
      assert match?({:error, _}, :sys.get_state(ctx.agents).outcome)
      AccessProgram.available(ctx.vm, true)
      exos!(ctx)

      assert run(ctx, &ExOSAccess.closing/0) == ["builds"]
      assert change(ctx, []) == done([], ["agents", "builds"])
      assert {AccessProgram.covered(ctx.vm), granted(ctx)} == {[], []}
    end

    test "is confirmed after a lost answer from each", ctx do
      AccessProgram.change(ctx.vm, answer: :lost)
      ExOSPolicy.set(ctx.policy, put: :lost)
      # exOS says at once that it has the document. The VM is asked at the next check.
      assert change(ctx, ["agents"]) == done(["agents"], ["builds"])
      assert List.last(AccessProgram.sent(ctx.vm))["projects"] == ["agents"]
    end

    # Each command triggers delivery. Keep the periodic check from taking the final
    # answer before the command that should report the project as closed.
    @tag delivery_interval: 3_600_000
    test "is not confirmed by a list or a document that did not arrive", ctx do
      AccessProgram.change(ctx.vm, answer: :dropped)
      ExOSPolicy.set(ctx.policy, put: :held)
      before = length(exos_requests())
      assert change(ctx, ["agents"], 0) == left(["agents"], [], "builds", ["incus", "exos"])

      # Both workers must finish their first attempt before the fixtures change.
      assert :sys.get_state(ctx.delivery).outcome == :failed
      assert match?({:error, _}, :sys.get_state(ctx.agents).outcome)
      assert Enum.any?(Enum.drop(exos_requests(), before), &(&1.method == "PUT"))
      assert List.last(AccessProgram.sent(ctx.vm))["projects"] == ["agents"]
      assert waiting(ctx) == [{"builds", ["incus", "exos"]}]
      assert AccessProgram.covered(ctx.vm) == ["agents", "builds"]
      assert granted(ctx) == ["agents", "builds"]

      sent = length(AccessProgram.sent(ctx.vm))
      AccessProgram.change(ctx.vm, answer: :ignored)
      ExOSPolicy.set(ctx.policy, put: :answered)
      assert_waiting_for(ctx, "incus")
      assert :sys.get_state(ctx.delivery).outcome == :failed
      assert length(AccessProgram.sent(ctx.vm)) > sent
      assert granted(ctx) == ["agents"]
      assert AccessProgram.covered(ctx.vm) == ["agents", "builds"]

      AccessProgram.change(ctx.vm, answer: :given)
      assert change(ctx, ["agents"]) == done(["agents"], ["builds"])
      assert confirmed(ctx) == ["agents"]
    end

    test "is refused by Incus at once while exOS does not answer", ctx do
      :ok = stop_supervised(ExOSRouter)
      assert_waiting_for(ctx, "exos")
      assert AccessProgram.covered(ctx.vm) == ["agents"]
      assert access(ctx) == :none
    end

    test "is never covered after a start when it was closed while the VM was off", ctx do
      AccessProgram.change(ctx.vm, runtime: "stopped")
      :ok = stop_supervised(ExOSRouter)
      started = System.monotonic_time(:millisecond)
      # Incus has nothing to confirm, and there is no use in waiting for exOS.
      assert change(ctx, ["agents"]) == left(["agents"], [], "builds", ["exos"])
      assert System.monotonic_time(:millisecond) - started < 5_000
      assert waiting(ctx) == [{"builds", ["exos"]}]

      AccessProgram.restart(ctx.vm)
      assert AccessProgram.covered(ctx.vm) == []
      AccessProgram.change(ctx.vm, runtime: "ready")
      exos!(ctx)
      eventually(fn -> waiting(ctx) == [] end)
      start = AccessProgram.get(ctx.vm, :start)
      lists = for %{"start" => ^start} = list <- AccessProgram.sent(ctx.vm), do: list["projects"]
      assert lists != [] and Enum.all?(lists, &(&1 == ["agents"]))
    end

    test "is not taken as gone from Incus because the daemon does not answer", ctx do
      :ok = stop_supervised(HTTPFixture)
      assert_waiting_for(ctx, "incus")
    end

    test "can be the last one", ctx do
      assert change(ctx, []) == done([], ["agents", "builds"])
      assert {AccessProgram.covered(ctx.vm), granted(ctx)} == {[], []}
      assert %{"projects" => [], "revision" => 2} = List.last(AccessProgram.sent(ctx.vm))
      # The agreement to changes stays, and exOS has nothing of it.
      assert access(ctx) == :changes
    end

    test "that is named alone closes, and the others stay", ctx do
      assert alone(ctx, "builds") ==
               {:ok, %{project: "builds", cancelled: false, closing: [], route: "exos"}}

      assert AccessProgram.covered(ctx.vm) == ["agents"]
      assert granted(ctx) == ["agents"]
      assert run(ctx, &Projects.list/0) == ["agents"]
      assert access(ctx) == :changes
    end

    test "that is named alone is not closed until exOS has confirmed it", ctx do
      :ok = stop_supervised(ExOSRouter)
      left = fn sides -> [%{"project" => "builds", "waiting_for" => sides}] end
      assert {:ok, %{project: "builds", closing: closing}} = alone(ctx, "builds", 0)
      assert closing in [left.(["exos"]), left.(["incus", "exos"])]

      # The other one says nothing about this one.
      assert {:ok, %{project: "agents", closing: [%{"project" => "agents"}]}} =
               alone(ctx, "agents", 0)

      exos!(ctx)
      eventually(fn -> waiting(ctx) == [] end)
    end

    test "that is new is refused, and nothing is changed or sent", ctx do
      before = {records(ctx), length(AccessProgram.sent(ctx.vm)), ExOSPolicy.document(ctx.policy)}

      for names <- [["agents", "new"], ["agents", "builds", "new"]] do
        assert change(ctx, names) == {:error, :projects_in_use}
      end

      assert {records(ctx), length(AccessProgram.sent(ctx.vm)), ExOSPolicy.document(ctx.policy)} ==
               before

      assert access(ctx) == :changes
    end
  end

  test "a lost reader key does not keep a project open", ctx do
    # The host ID and both keys of a new disk, which then belongs to this Mac.
    :ok = Identity.settle(ctx.state, ctx.uid, %{"state" => "absent", "host_id" => nil})
    {:ok, %{host_id: host}} = Identity.signer(ctx.state, ctx.uid)
    AccessProgram.change(ctx.vm, host: host)

    ctx =
      replace_daemon!(ctx, fn
        %{target: "/runtime/health"} ->
          %{status: 200, body: %{exos_seed: %{state: "absent", host_id: host}}}

        request ->
          AccessProgram.answer(ctx.vm, request)
      end)

    switch!(ctx, "exos")
    identity!(ctx)
    agents!(ctx)
    agent!(ctx, "claude")
    eventually(fn -> confirmed(ctx) == ["agents", "builds"] end)

    [file] = Path.wildcard(Path.join(ctx.state.state_dir, "server/exos-reader/*.key"))
    File.rm!(file)
    SeedDelivery.kick(ctx.state)
    eventually(fn -> SeedDelivery.problem(ctx.state) == {:reader_key, :missing} end)

    assert change(ctx, ["agents"]) == done(["agents"], ["builds"])
    assert AccessProgram.covered(ctx.vm) == ["agents"]
    assert granted(ctx) == ["agents"]
    assert SeedDelivery.problem(ctx.state) == {:reader_key, :missing}
  end

  describe "on the direct route, a project" do
    test "waits for nobody where exOS never had access, and is not called closed", ctx do
      assert change(ctx, ["agents"]) == done(["agents"], [])
      assert change(ctx, []) == done([], [])
      assert exos_paths() == []
    end

    test "waits for Incus once the list was sent, and for exOS after a rollback", ctx do
      switch!(ctx, "exos")
      agents!(ctx)
      agent!(ctx, "claude")
      :ok = stop_supervised(ExOSRouter)
      switch!(ctx, "direct")
      deliver!(ctx)
      eventually(fn -> confirmed(ctx) == ["agents", "builds"] end)
      assert_waiting_for(ctx, "exos")
      assert AccessProgram.covered(ctx.vm) == ["agents"]
      exos!(ctx)
      assert change(ctx, ["agents"]) == done(["agents"], [])
      assert granted(ctx) == []
    end
  end

  test "both are told at once, and not only at the next interval", ctx do
    switch!(ctx, "exos")
    deliver!(ctx, 3_600_000)
    agents!(ctx, 3_600_000)
    agent!(ctx, "claude")
    eventually(fn -> confirmed(ctx) == ["agents", "builds"] end)
    assert change(ctx, ["agents"]) == done(["agents"], ["builds"])
  end

  test "the owner waits ten seconds, unless it is configured otherwise", ctx do
    switch!(ctx, "exos")
    agents!(ctx)
    agent!(ctx, "claude")
    :ok = stop_supervised(ExOSRouter)

    changing =
      Task.async(fn -> run(ctx, fn -> Closing.change(ctx.state, ctx.uid, ["agents"]) end) end)

    assert Task.yield(changing, 9_000) == nil
    assert {:ok, answer} = Task.yield(changing, 5_000)
    assert answer == left(["agents"], [], "builds", ["exos"])
  end

  defp done(projects, closed),
    do: {:ok, %{projects: projects, closed: closed, closing: []}}

  defp left(projects, closed, name, sides) do
    closing = [%{"project" => name, "waiting_for" => sides}]
    {:ok, %{projects: projects, closed: closed, closing: closing}}
  end

  defp change(ctx, names, wait_ms \\ 10_000),
    do: run(ctx, fn -> Closing.change(ctx.state, ctx.uid, names, wait_ms: wait_ms) end)

  defp alone(ctx, name, wait_ms \\ 10_000) do
    run(ctx, fn ->
      %{id: id, revision: revision} = Projects.named(name)
      Closing.close(ctx.state, ctx.uid, {id, revision}, wait_ms: wait_ms)
    end)
  end

  # A short command can return before either worker answers. Keep one side blocked
  # and check the exact reply again once the other has confirmed.
  defp assert_waiting_for(ctx, side) do
    expected = left(["agents"], [], "builds", [side])
    both = left(["agents"], [], "builds", ["incus", "exos"])
    assert change(ctx, ["agents"], 0) in [expected, both]
    eventually(fn -> waiting(ctx) == [{"builds", [side]}] end)
    assert change(ctx, ["agents"], 0) == expected
  end

  defp waiting(ctx) do
    for %{"project" => name, "waiting_for" => sides} <-
          run(ctx, fn -> Closing.waiting(ctx.state, ctx.uid) end),
        do: {name, sides}
  end

  # The projects that exOS has in a grant for an agent.
  defp granted(ctx) do
    (ExOSPolicy.document(ctx.policy) || %{"grants" => []})["grants"]
    |> Enum.flat_map(& &1["namespaces"])
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp confirmed(ctx) do
    case run(ctx, &ExOSAccess.list/0) do
      %{current_state: "confirmed", projects: projects} -> projects
      _ -> nil
    end
  end

  defp access(ctx) do
    with {:ok, _, access} <-
           run(ctx, fn -> WorkloadRoutes.access(ctx.token, DateTime.utc_now()) end),
         do: access
  end

  defp records(ctx) do
    run(ctx, fn ->
      for schema <- [Project, Grant, ProjectList, OwnerGrant],
          do: Repo.aggregate(Event.of(schema), :count)
    end) ++ [run(ctx, &Projects.list/0)]
  end

  defp switch!(ctx, route),
    do: run(ctx, fn -> {:ok, _} = WorkloadRoutes.change(ctx.uid, route) end)

  # With changes in every agent project.
  defp agent!(ctx, name) do
    {:ok, token, _} =
      run(ctx, fn -> OwnerGrantsDelivery.add(ctx.state, ctx.uid, name, true, []) end)

    {:ok, id, _} = Macus.Auth.Token.parse(token)
    StoreFixtures.access!(ctx.state, ctx.uid, name)
    :ok = run(ctx, fn -> OwnerGrantsDelivery.settle(ctx.state) end)
    allowed = ExOSPolicy.allowed(ctx.policy, "agent:" <> name)
    assert {@create, "builds"} in allowed and {@create, "agents"} in allowed
    id
  end

  defp agents!(ctx, interval \\ 50) do
    client = {__MODULE__, :client, [ctx.client]}
    opts = [state: ctx.state, uid: ctx.uid, client: client, interval_ms: interval]
    start_supervised!({OwnerGrantsDelivery, opts})
  end

  defp deliver!(ctx, interval \\ 50) do
    {:ok, client} = Macus.Runtime.Client.new(ctx.state, ctx.uid)
    seed = {__MODULE__, :seed, [ctx.key]}
    opts = [state: ctx.state, client: client, seed: seed, interval_ms: interval]
    start_supervised!({Incus.Access.Delivery, opts})
  end

  # Both deliveries with the identity of this Mac, as a release starts them.
  defp identity!(ctx) do
    {:ok, client} = Macus.Runtime.Client.new(ctx.state, ctx.uid)
    args = [ctx.state, ctx.uid]
    source = for name <- [:seed, :compare, :settle], do: {name, {Identity, name, args}}

    name =
      {:via, Registry, {Store.registry(), {SeedDelivery, Configuration.gateway_dir(ctx.state)}}}

    start_supervised!({SeedDelivery, [client: client, name: name, interval_ms: 50] ++ source})

    opts = [state: ctx.state, client: client, seed: {Identity, :signer, args}, interval_ms: 50]
    start_supervised!({Incus.Access.Delivery, [compares_host: true] ++ opts})
  end

  defp exos!(ctx, handler \\ nil) do
    path = Configuration.exos_socket(ctx.state)
    File.rm(path)
    handler = handler || ExOSPolicy.handler(ctx.policy)
    start_supervised!({ExOSRouter, path: path, seed: ctx.seed, handler: handler})
  end

  # exOS answers no change until it is released.
  defp hold_exos!(ctx) do
    test = self()
    :ok = stop_supervised(ExOSRouter)

    exos!(ctx, fn request ->
      if request.method == "PUT" do
        send(test, {:held, self()})
        receive do: (:go -> :ok)
      end

      ExOSPolicy.handler(ctx.policy).(request)
    end)
  end

  defp release_exos!(_ctx) do
    assert_receive {:held, exos}, 5_000
    send(exos, :go)
  end

  defp exos_paths,
    do: exos_requests() |> Enum.map(& &1.path) |> Enum.uniq() |> Enum.sort()

  defp exos_requests do
    {:ok, supervisor} = ExUnit.fetch_test_supervisor()
    {_, pid, _, _} = List.keyfind(Supervisor.which_children(supervisor), ExOSRouter, 0)
    ExOSRouter.verified(pid)
  end

  defp daemon_targets(ctx),
    do:
      ctx.daemon |> HTTPFixture.requests() |> Enum.map(& &1.target) |> Enum.uniq() |> Enum.sort()

  defp daemon!(ctx, handler \\ nil) do
    path = Configuration.runtime_socket(ctx.state)
    File.rm(path)
    handler = handler || (&AccessProgram.answer(ctx.vm, &1))
    start_supervised!({HTTPFixture, transport: :gen_tcp, path: path, handler: handler})
  end

  defp replace_daemon!(ctx, handler) do
    :ok = stop_supervised(HTTPFixture)
    %{ctx | daemon: daemon!(ctx, handler)}
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)

  defp eventually(check, left \\ 1_000) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("it did not happen")
      true -> Process.sleep(10) && eventually(check, left - 1)
    end
  end
end
