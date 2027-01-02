defmodule Macus.ExOS.BaselineOrderTest do
  @moduledoc """
  The baseline and the owner grants together, with a test for each row of design
  decision 5 of `deliver-exos-baseline`. The appliance and the policy of exOS are
  fixtures (`Macus.TestSupport.BaselineAppliance`, `Macus.TestSupport.ExOSPolicy`).
  The baseline that the first one has in force is the one of the second.

  Each step is one check of one of the two processes. The one for the owner grants
  runs only for its own step here, so between any two steps it was stopped. After
  every step `safe!/1` holds.
  """

  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Access.{Agents, Grant, Grants, Image, ImageVersion, Project, Projects, Source}
  alias Macus.ExOS.{BaselineDelivery, Client, Key, OwnerGrantsDelivery, SeedDelivery}

  alias Macus.Store.{
    Actor,
    BearerToken,
    BearerTokens,
    Event,
    ExOSBaseline,
    ExOSBaselines,
    ExOSIdentity,
    Governed,
    OwnerGrant,
    WorkloadRoutes
  }

  alias Macus.TestSupport.{BaselineAppliance, ExOSPolicy, ExOSRouter, StoreFixtures}

  @create "incus_instance_create"
  @gib 1_073_741_824
  @config %{"cpu_count" => 4, "memory_mib" => 4096, "data_disk_gib" => 32}
  @smaller %{"cpu_count" => 2, "memory_mib" => 3072, "data_disk_gib" => 16}
  @larger %{"cpu_count" => 8, "memory_mib" => 8192, "data_disk_gib" => 64}

  setup do
    root = Path.join(System.tmp_dir!(), "mxb-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    store = StoreFixtures.start!(state, uid)
    StoreFixtures.projects!(state, uid, ["agents", "builds"])
    {:ok, key} = Key.create(state, uid)
    Store.run(state, fn -> ExOSIdentity.adopt_host!("vz") end)

    names = [gateway: "macus", audience: "vz", target: "local", domain: "macus.internal"]
    {:ok, client} = Client.new(state, uid, [key: key] ++ names)

    seed = %{
      "version" => 1,
      "host_id" => "vz",
      "domain" => "macus.internal",
      "targets" => ["vz", "local"],
      "gateways" => [%{"id" => "macus", "keys" => [Key.seed_entry(key)]}]
    }

    policy = start_supervised!({ExOSPolicy, []})
    path = Configuration.exos_socket(state)
    router = [path: path, seed: seed]
    start_supervised!({ExOSRouter, [{:handler, ExOSPolicy.handler(policy)} | router]})
    vm = BaselineAppliance.start!(state)
    BaselineAppliance.run!(vm, "vz")
    {:ok, runtime} = Macus.Runtime.Client.new(state, uid)

    ctx = %{state: state, uid: uid, store: store, client: client, policy: policy, vm: vm}
    ctx = Map.merge(ctx, %{runtime: runtime, router: router})

    run(ctx, fn ->
      for {name, letter} <- [{"debian/13", "a"}, {"alpine/3.23", "b"}],
          do: name |> image!() |> version!(letter)
    end)

    :delivered = deliver(ctx)
    look(ctx)
    :active = deliver(ctx)

    # Both are connected before the switch.
    with_access(ctx, fn ->
      for name <- ["claude", "codex"], do: connect!(ctx, name, true)
      StoreFixtures.access!(state, uid, "claude")
      StoreFixtures.access!(state, uid, "codex", ["agents"])
      run(ctx, fn -> {:ok, 1} = WorkloadRoutes.change(uid, "exos") end)
      connect!(ctx, "claude", true)
    end)

    finish!(ctx)
    assert allowed(ctx, "claude") == ["agents", "builds"]
    assert limits(ctx) == %{"cpu" => 4, "memory_bytes" => 3 * @gib, "disk_bytes" => 24 * @gib}
    ctx
  end

  def client(client), do: {:ok, client}

  @pending {:error, {:not_sent, "policy_baseline_pending"}}

  # What each row changes, and what of it to look for in the two documents.
  @rows %{
    "another project" => {:open, {:project, "later"}, :more},
    "another version of an agreed image" => {:update, {:image, "c"}, :more},
    "a larger VM" => {{:resize, @larger}, {:limit, "cpu", 8}, :more},
    "a project closed" => {:close, {:project, "builds"}, :less},
    "an image removed" => {:remove, {:image, "b"}, :less},
    "a smaller VM" => {{:resize, @smaller}, {:limit, "memory_bytes", 3 * @gib}, :less},
    "a VM with fewer CPUs only" =>
      {{:resize, %{@config | "cpu_count" => 1}}, {:limit, "cpu", 4}, :less},
    "a version that is replaced" => {:replace, {:image, "a"}, :less}
  }

  @orders %{
    more: [{false, false}, {true, false}, {true, true}],
    less: [{true, true}, {true, false}, {false, false}]
  }

  describe "design decision 5:" do
    for {title, {change, thing, kind}} <- @rows, stop <- [:nothing, :server, :vm] do
      test "#{title}, with a stop of #{stop} between any two steps", ctx do
        thing = unquote(Macro.escape(thing))
        ready!(ctx, unquote(Macro.escape(change)))
        before = [has(ctx, thing)]
        change!(ctx, unquote(Macro.escape(change)))
        seen = before ++ finish!(ctx, thing, unquote(stop))
        assert Enum.dedup(seen) == @orders[unquote(kind)]
        refute run(ctx, &ExOSBaselines.leaving?/0)
        # Another round finds nothing to do.
        counts = counts(ctx)
        finish!(ctx)
        assert counts(ctx) == counts
      end
    end

    test "a new version comes before the oldest one goes", ctx do
      ready!(ctx, :replace)
      assert images(ctx) == prints(~w(a b))
      change!(ctx, :replace)

      # Until the baseline has the new ones, the agent keeps the old one.
      agents!(ctx)
      assert images(ctx) == prints(~w(a b))
      # The baseline has the old and the new, then the owner grants change.
      assert {deliver(ctx), look(ctx), deliver(ctx)} == {:delivered, :ok, :active}
      assert bounds(ctx)["images"] == prints(~w(a b c d))
      assert images(ctx) == prints(~w(a b))
      agents!(ctx)
      assert images(ctx) == prints(~w(b c d))
      assert bounds(ctx)["images"] == prints(~w(a b c d))
      finish!(ctx)
      assert bounds(ctx)["images"] == prints(~w(b c d))

      assert run(ctx, fn ->
               Repo.all(
                 from v in ImageVersion,
                   order_by: v.id,
                   select: {v.fingerprint, v.current_state}
               )
             end) ==
               Enum.zip(prints(~w(a b c d)), ~w(dropped current previous current))
    end
  end

  describe "a lost answer" do
    for {title, {change, thing, kind}} <- @rows,
        fault <- [:baseline_lost, :baseline_gone, :grants_lost, :grants_unavailable, :grants_held] do
      test "#{title}: #{fault}", ctx do
        thing = unquote(Macro.escape(thing))
        ready!(ctx, unquote(Macro.escape(change)))
        before = [has(ctx, thing)]
        change!(ctx, unquote(Macro.escape(change)))
        fault!(ctx, unquote(fault))
        seen = for _ <- 1..2, step <- [:agents, :baseline, :look], do: step!(ctx, step, thing)
        fault!(ctx, nil)
        # A document that was held arrives, or is too old by now.
        ExOSPolicy.arrive(ctx.policy)
        safe!(ctx)
        seen = before ++ seen ++ [has(ctx, thing)] ++ finish!(ctx, thing, :server)
        assert Enum.dedup(seen) == @orders[unquote(kind)]
      end
    end

    test "keeps a closed project in the baseline while the document can arrive", ctx do
      # A document that still names the project is on its way when the owner closes it.
      connect_later!(ctx)
      ExOSPolicy.set(ctx.policy, put: :held)
      agents!(ctx)
      ExOSPolicy.set(ctx.policy, put: {:refused, 503, "policy_unavailable"})
      change!(ctx, :close)
      agents!(ctx)

      for _ <- 1..2 do
        assert deliver(ctx) == :active
        look(ctx)
      end

      assert {true, _} = has(ctx, {:project, "builds"})
      ExOSPolicy.set(ctx.policy, put: :answered)
      ExOSPolicy.arrive(ctx.policy)
      safe!(ctx)
      finish!(ctx)
      assert has(ctx, {:project, "builds"}) == {false, false}
    end
  end

  describe "the closed project" do
    test "leaves a request in another project that can still be approved", ctx do
      approver = &%{owner() | "namespaces" => [&1]}
      assert document(ctx)["approvers"] == [approver.("agents"), approver.("builds")]
      claims = claims("claude")
      change!(ctx, :close)

      for _ <- 1..3, step <- [:agents, :baseline, :look] do
        step!(ctx, step)
        assert ExOSPolicy.writes?(ctx.policy, claims, @create, "agents")
        assert approver.("agents") in document(ctx)["approvers"]
      end

      # The one of Macus for the closed project is gone, in both documents.
      assert document(ctx)["approvers"] == [approver.("agents")]
      assert [%{"namespaces" => ["agents"]}] = ExOSPolicy.bounds(ctx.policy)["approvers"]
      refute ExOSPolicy.writes?(ctx.policy, claims, @create, "builds")
    end

    test "stays in the baseline while another entry names it, then only its approvers", ctx do
      grant = %{
        "id" => "mine",
        "approval" => "restricted",
        "principals" => ["agent:other"],
        "targets" => ["local"],
        "operations" => ["incus_instance_get"],
        "namespaces" => ["agents", "builds"]
      }

      both = %{owner() | "namespaces" => ["builds", "agents"]}

      # The owner writes a document of their own, in another way.
      write!(ctx, fn document ->
        %{document | "grants" => document["grants"] ++ [grant], "approvers" => [both]}
      end)

      change!(ctx, :close)
      finish!(ctx)
      assert has(ctx, {:project, "builds"}) == {true, true}

      assert waiting(ctx) == [
               %{
                 "kind" => "project",
                 "value" => "builds",
                 "entries" => ["grants/mine", "approvers/0"]
               }
             ]

      assert grant in document(ctx)["grants"]
      assert document(ctx)["approvers"] == [both]
      # Agents have nothing there.
      assert allowed(ctx, "claude") == ["agents"]
      refute ExOSPolicy.writes?(ctx.policy, claims("claude"), @create, "builds")

      # exOS goes on taking documents of Macus.
      sent = counts(ctx).documents
      connect_later!(ctx)
      finish!(ctx)
      assert counts(ctx).documents > sent
      assert has(ctx, {:project, "builds"}) == {true, true}

      write!(ctx, &%{&1 | "grants" => List.delete(&1["grants"], grant)})
      finish!(ctx)

      assert waiting(ctx) == [
               %{"kind" => "project", "value" => "builds", "entries" => ["approvers/0"]}
             ]

      assert document(ctx)["approvers"] == [both]
      assert has(ctx, {:project, "builds"}) == {true, true}

      write!(ctx, &%{&1 | "approvers" => [%{both | "namespaces" => ["agents"]}]})
      finish!(ctx)
      assert waiting(ctx) == []
      assert has(ctx, {:project, "builds"}) == {false, false}
      assert document(ctx)["approvers"] == [%{both | "namespaces" => ["agents"]}]
    end

    test "stays the same with an image and a limit of the owner's entry", ctx do
      [entry] = for %{"id" => "macus:changes:claude:" <> _} = e <- document(ctx)["grants"], do: e
      mine = %{entry | "id" => "mine", "principals" => ["agent:other"]}
      write!(ctx, &%{&1 | "grants" => &1["grants"] ++ [mine]})
      change!(ctx, :remove)
      change!(ctx, {:resize, @smaller})
      finish!(ctx)

      assert waiting(ctx) |> Enum.map(&{&1["kind"], &1["value"], &1["entries"]}) |> Enum.sort() ==
               Enum.sort([
                 {"image", print("b"), ["grants/mine"]},
                 {"limit", "cpu", ["grants/mine"]},
                 {"limit", "disk_bytes", ["grants/mine"]},
                 {"limit", "memory_bytes", ["grants/mine"]}
               ])

      assert mine in document(ctx)["grants"]
      assert images(ctx) == prints(~w(a))
      assert limits(ctx) == %{"cpu" => 2, "memory_bytes" => 2 * @gib, "disk_bytes" => 12 * @gib}
      # All containers together never get more than the VM has.
      assert [%{"memory_bytes" => memory}] = ExOSPolicy.bounds(ctx.policy)["capacity"]
      assert memory == 2 * @gib

      # The owner corrects a part of it. The baseline follows as far as it can.
      partly = %{mine | "images" => prints(~w(a)), "limits" => %{mine["limits"] | "cpu" => 3}}
      write!(ctx, &%{&1 | "grants" => List.delete(&1["grants"], mine) ++ [partly]})
      finish!(ctx)
      assert bounds(ctx)["limits"]["cpu"] == 3
      assert bounds(ctx)["images"] == prints(~w(a))
      write!(ctx, &%{&1 | "grants" => List.delete(&1["grants"], partly)})
      finish!(ctx)
      assert waiting(ctx) == []
      assert bounds(ctx)["limits"] == limits(ctx)
    end

    test "that is opened again before the baseline changed stays, and works", ctx do
      change!(ctx, :open)
      finish!(ctx)
      close!(ctx, "later")
      agents!(ctx)
      assert has(ctx, {:project, "later"}) == {true, false}
      # A baseline without it is on its way when the owner opens it again.
      assert deliver(ctx) == :delivered
      change!(ctx, :open)
      # exOS would refuse a document with it later, so none is sent now.
      agents!(ctx)
      assert has(ctx, {:project, "later"}) == {true, false}
      look(ctx)
      safe!(ctx)
      agents!(ctx)
      finish!(ctx)
      assert has(ctx, {:project, "later"}) == {true, true}
      assert allowed(ctx, "claude") == ["agents", "builds", "later"]
    end
  end

  describe "the approver entries of Macus" do
    test "go once, and the same one of the owner stays", ctx do
      mine = %{owner() | "namespaces" => ["builds"]}
      assert mine in document(ctx)["approvers"]

      # The owner writes the same entry again, in a document of their own.
      write!(ctx, &%{&1 | "approvers" => [mine | &1["approvers"]]})
      change!(ctx, :close)
      finish!(ctx)
      # Macus cannot know any more which one is its own, so it takes none.
      assert Enum.count(document(ctx)["approvers"], &(&1 == mine)) == 2

      assert [%{"value" => "builds", "entries" => ["approvers/0", "approvers/2"]}] =
               waiting(ctx)

      assert allowed(ctx, "claude") == ["agents"]
    end

    test "are not written where the owner's entry is enough", ctx do
      both = %{owner() | "namespaces" => ["agents", "builds"]}
      write!(ctx, &%{&1 | "approvers" => [both]})
      finish!(ctx)
      connect_later!(ctx)
      finish!(ctx)
      assert document(ctx)["approvers"] == [both]
      change!(ctx, :open)
      finish!(ctx)
      assert document(ctx)["approvers"] == [both, %{owner() | "namespaces" => ["later"]}]
      # That one is from Macus, and goes with its project.
      close!(ctx, "later")
      finish!(ctx)
      assert document(ctx)["approvers"] == [both]
      assert has(ctx, {:project, "later"}) == {false, false}
    end

    test "are known again after a restored data disk", ctx do
      earlier = document(ctx)
      change!(ctx, :open)
      finish!(ctx)
      assert length(document(ctx)["approvers"]) == 3
      ExOSPolicy.set(ctx.policy, current: earlier, used: used(earlier))
      change!(ctx, :close)
      finish!(ctx)

      assert Enum.map(document(ctx)["approvers"], & &1["namespaces"]) == [["agents"], ["later"]]
      assert has(ctx, {:project, "builds"}) == {false, false}
    end

    test "go from a data disk of before the project was closed", ctx do
      earlier = document(ctx)
      change!(ctx, :close)
      finish!(ctx)
      assert has(ctx, {:project, "builds"}) == {false, false}
      ExOSPolicy.set(ctx.policy, current: earlier, used: used(earlier))
      assert "approvers/1" in Enum.map(ExOSPolicy.beyond(ctx.policy), & &1["entry"])

      # One document that fits again. The baseline does not get longer for it.
      for _ <- 1..2 do
        agents!(ctx)
        assert deliver(ctx) == :active
      end

      assert ExOSPolicy.beyond(ctx.policy) == []
      assert Enum.map(document(ctx)["approvers"], & &1["namespaces"]) == [["agents"]]
      assert has(ctx, {:project, "builds"}) == {false, false}
    end

    for way <- [:corrected, :opened] do
      test "are the owner's for a new store, until the owner acts: #{way}", ctx do
        :ok = drop_store!(ctx)
        StoreFixtures.projects!(ctx.state, ctx.uid)
        renew!(ctx)
        run(ctx, fn -> {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos") end)
        before = document(ctx)["approvers"]
        agents!(ctx)
        # The baseline does not grow because of them, and Macus changes none. exOS
        # takes no document of Macus until then.
        assert has(ctx, {:project, "builds"}) == {false, true}
        assert document(ctx)["approvers"] == before
        assert "approvers/1" in Enum.map(ExOSPolicy.beyond(ctx.policy), & &1["entry"])

        case unquote(way) do
          :corrected ->
            write!(ctx, &%{&1 | "grants" => [], "approvers" => Enum.take(before, 1)})

          :opened ->
            run(ctx, fn -> {:ok, _} = WorkloadRoutes.change(ctx.uid, "direct") end)
            StoreFixtures.projects!(ctx.state, ctx.uid, ["agents", "builds"])
            renew!(ctx)
            run(ctx, fn -> {:ok, _} = WorkloadRoutes.change(ctx.uid, "exos") end)
        end

        sent = counts(ctx).documents

        with_access(ctx, fn ->
          connect!(ctx, "claude", true)
          StoreFixtures.access!(ctx.state, ctx.uid, "claude", ["agents"])
          connect!(ctx, "claude", true)
        end)

        assert counts(ctx).documents > sent
        assert ExOSPolicy.beyond(ctx.policy) == []
        assert allowed(ctx, "claude") == ["agents"]
        assert document(ctx)["approvers"] == Enum.take(before, length(document(ctx)["approvers"]))
      end
    end
  end

  test "both processes come to the end by themselves after one change", ctx do
    seed = [
      client: ctx.runtime,
      seed: {__MODULE__, :no_seed, []},
      baseline: {__MODULE__, :deliver_and_look, [ctx]},
      interval_ms: 3_600_000,
      name: {:via, Registry, {Store.registry(), {SeedDelivery, gateway(ctx)}}}
    ]

    update = &BaselineAppliance.set!(ctx.vm, seed: Map.put(&1, "state", "installed"))
    update.(BaselineAppliance.get(ctx.vm, :seed))
    start_supervised!({SeedDelivery, seed})
    access!(ctx)

    change!(ctx, :close)
    OwnerGrantsDelivery.kick(ctx.state)
    assert eventually(fn -> has(ctx, {:project, "builds"}) == {false, false} end)

    change!(ctx, :open)
    SeedDelivery.kick(ctx.state)
    assert eventually(fn -> has(ctx, {:project, "later"}) == {true, true} end)
    safe!(ctx)
  end

  def no_seed, do: :error

  # exOS reads each file within five seconds, and the next check comes soon after it.
  # The store can change meanwhile, so that the next check delivers another file. exOS
  # reads that one too.
  def deliver_and_look(ctx, client, rounds \\ 5) do
    outcome = BaselineDelivery.bring_in_line(ctx.state, client)

    if outcome in [:delivered, :stored] and rounds > 0 do
      look(ctx)
      deliver_and_look(ctx, client, rounds - 1)
    else
      outcome
    end
  end

  describe "while another baseline is on its way" do
    test "less still goes from the owner grants at once", ctx do
      # exOS has not read the file with the smaller limits.
      change!(ctx, {:resize, @smaller})
      assert deliver(ctx) == :delivered
      change!(ctx, :remove)
      agents!(ctx)
      assert limits(ctx) == %{"cpu" => 2, "memory_bytes" => 2 * @gib, "disk_bytes" => 12 * @gib}
      assert images(ctx) == prints(~w(a))
      safe!(ctx)
      finish!(ctx)
      assert has(ctx, {:image, "b"}) == {false, false}
    end

    test "an image that comes back waits for the next one", ctx do
      ready!(ctx, :update)
      change!(ctx, :remove)
      agents!(ctx)
      assert deliver(ctx) == :delivered
      run(ctx, fn -> "alpine/3.23" |> image!() |> version!("b") end)
      agents!(ctx)
      assert images(ctx) == prints(~w(a))
      look(ctx)
      safe!(ctx)
      finish!(ctx)
      assert has(ctx, {:image, "b"}) == {true, true}
    end

    test "a read that exOS has stays, although another document can still arrive", ctx do
      run(ctx, fn ->
        {:ok, _, _} = Agents.add(ctx.uid, "third", false, [])
        project = Repo.get_by!(Project, name: "agents", current_state: "active")
        {:ok, _} = Projects.admit(ctx.uid, {project.id, project.revision}, "agent:third")
      end)

      ExOSPolicy.set(ctx.policy, put: :held)
      for _ <- 1..2, do: agents!(ctx)
      [_, first] = Agent.get(ctx.policy, & &1.held)
      ExOSPolicy.set(ctx.policy, put: :answered, held: [first])
      ExOSPolicy.arrive(ctx.policy)
      assert [_ | _] = ExOSPolicy.allowed(ctx.policy, "agent:third")

      change!(ctx, :open)
      assert deliver(ctx) == :delivered
      # Only the next document shows whether it is kept.
      close!(ctx, "builds")
      before = document(ctx)["revision"]
      agents!(ctx)
      assert document(ctx)["revision"] > before
      assert [_ | _] = ExOSPolicy.allowed(ctx.policy, "agent:third")
      safe!(ctx)
    end
  end

  describe "an owner who agrees while another baseline is on its way" do
    setup ctx do
      reader!(ctx, "third")
      # Only the VM changes, and exOS has not read the file.
      change!(ctx, {:resize, @larger})
      assert deliver(ctx) == :delivered
      %{tokens: tokens(ctx, "third")}
    end

    test "gets it once exOS has read it, and others lose theirs meanwhile", ctx do
      access!(ctx)
      command = Task.async(fn -> agree(ctx, "third") end)
      assert eventually(fn -> agreements(ctx, "third") == ["requested"] end)
      assert [_ | _] = ExOSPolicy.allowed(ctx.policy, "agent:codex")
      run(ctx, fn -> {:ok, _} = Agents.remove(ctx.uid, "codex") end)
      assert eventually(fn -> ExOSPolicy.allowed(ctx.policy, "agent:codex") == [] end)
      assert agreements(ctx, "third") == ["requested"]
      assert Task.yield(command, 0) == nil

      look(ctx)
      assert {:ok, token, _client} = Task.await(command, 15_000)
      assert is_binary(token)
      assert agreements(ctx, "third") == ["active"]
      assert allowed(ctx, "third") == ["agents"]
      safe!(ctx)
      :ok = stop_supervised(OwnerGrantsDelivery)
      finish!(ctx)
      assert allowed(ctx, "third") == ["agents"]
    end

    test "is told to try again if exOS takes too long, and gets nothing later", ctx do
      access!(ctx)
      # Time for a second look and the request after it.
      started = System.monotonic_time(:millisecond)
      answer = agree_within(ctx, "third", 6_500)
      assert (System.monotonic_time(:millisecond) - started) in 1_000..4_500
      assert {:error, {:agreement, {:not_sent, "policy_baseline_pending"}} = reason} = answer
      assert {409, "conflict", message} = Macus.Control.Router.describe(reason)
      assert message =~ "No token was issued"
      assert message =~ "Try again in a few seconds"
      refute message =~ "refused"

      assert {agreements(ctx, "third"), tokens(ctx, "third")} == {["refused"], ctx.tokens}
      assert codes(ctx, "third") == ["policy_baseline_pending"]
      :ok = stop_supervised(OwnerGrantsDelivery)
      look(ctx)
      finish!(ctx)
      assert agreements(ctx, "third") == ["refused"]
      assert allowed(ctx, "third") == []
      assert tokens(ctx, "third") == ctx.tokens

      # The same command works then.
      with_access(ctx, fn -> assert {:ok, _, _} = agree(ctx, "third") end)
      assert allowed(ctx, "third") == ["agents"]
    end

    test "is not stopped by the late read of another agent", ctx do
      access!(ctx)
      # exOS has nothing of `codex` any more, and no document is needed for its end.
      run(ctx, fn -> {:ok, _} = Agents.remove(ctx.uid, "codex") end)
      gone = &Enum.reject(&1, fn grant -> "agent:codex" in grant["principals"] end)
      reader!(ctx, "fourth")
      write!(ctx, &update_in(&1["grants"], gone))
      assert {:ok, _, _} = agree(ctx, "codex")
      assert reach(ctx, "fourth", "look") == %{"agents" => "waiting"}
    end
  end

  test "an owner who agrees before a new project is in a baseline waits for both", ctx do
    seed = [
      client: ctx.runtime,
      seed: {__MODULE__, :no_seed, []},
      baseline: {__MODULE__, :deliver_and_look, [ctx]},
      interval_ms: 3_600_000,
      name: {:via, Registry, {Store.registry(), {SeedDelivery, gateway(ctx)}}}
    ]

    update = &BaselineAppliance.set!(ctx.vm, seed: Map.put(&1, "state", "installed"))
    update.(BaselineAppliance.get(ctx.vm, :seed))
    pid = start_supervised!({SeedDelivery, seed})
    :sys.get_state(pid)
    reader!(ctx, "third")
    change!(ctx, :open)
    admit!(ctx, "third", "later")
    access!(ctx)
    before = length(BaselineAppliance.baselines(ctx.vm))

    # The command wakes the delivery, which wakes this process. Neither waits for the
    # answer of the other.
    assert {:ok, _token, _client} = agree(ctx, "third")
    assert length(BaselineAppliance.baselines(ctx.vm)) == before + 1
    assert Enum.sort(allowed(ctx, "third")) == ["agents", "later"]
    safe!(ctx)
  end

  test "a project and a read that wait for a baseline are never called refused", ctx do
    # Not even after exOS refused a document for another reason.
    reader!(ctx, "third")
    ExOSPolicy.set(ctx.policy, put: {:refused, 409, "policy_clock_unreliable"})
    agents!(ctx)
    ExOSPolicy.set(ctx.policy, put: :answered)
    change!(ctx, :open)
    admit!(ctx, "third", "later")

    wait = fn ->
      log =
        capture_log(fn ->
          assert %{outcome: @pending, failures: 0} = access!(ctx)
          :ok = stop_supervised(OwnerGrantsDelivery)
        end)

      # Tests that run at the same time write to this log too.
      refute log =~ "policy_baseline_pending"

      for access <- ["look", "changes"],
          do:
            assert(
              reach(ctx, "claude", access) ==
                %{"agents" => "working", "builds" => "working", "later" => "waiting"}
            )

      assert reach(ctx, "third", "look")["later"] == "waiting"
      safe!(ctx)
    end

    # No baseline has the project yet, then one is on its way.
    wait.()
    assert deliver(ctx) == :delivered
    wait.()
    look(ctx)
    finish!(ctx)

    for access <- ["look", "changes"],
        do: assert(reach(ctx, "claude", access)["later"] == "working")

    assert reach(ctx, "third", "look") == %{"agents" => "working", "later" => "working"}
  end

  test "what waits for a baseline alone makes no first document", ctx do
    reader!(ctx, "third")
    change!(ctx, {:resize, @larger})
    assert deliver(ctx) == :delivered

    run(ctx, fn ->
      for n <- ["claude", "codex"], do: {:ok, _} = Agents.remove(ctx.uid, n)
    end)

    ExOSPolicy.set(ctx.policy, current: nil)
    sent = counts(ctx).documents
    agents!(ctx)
    assert {document(ctx), counts(ctx).documents} == {nil, sent}
  end

  test "a running process reads what exOS has when something has to go", ctx do
    access!(ctx)
    change!(ctx, :remove)
    OwnerGrantsDelivery.kick(ctx.state)
    [{pid, _}] = Registry.lookup(Store.registry(), {OwnerGrantsDelivery, gateway(ctx)})
    assert :sys.get_state(pid).outcome == :ok
    assert images(ctx) == prints(~w(a))
  end

  describe "a refused baseline" do
    test "stops nothing that the earlier one allows", ctx do
      change!(ctx, :open)
      assert deliver(ctx) == :delivered
      refuse!(ctx)
      assert deliver(ctx) == {:refused, "policy_malformed"}
      # The agent without a token for changes gets one, and the new project waits.
      with_access(ctx, fn -> connect!(ctx, "codex", true) end)
      agents!(ctx)
      assert allowed(ctx, "codex") == ["agents"]
      assert has(ctx, {:project, "later"}) == {false, false}
      safe!(ctx)
    end

    test "is a refusal for an owner who agrees, also while another project waits", ctx do
      reader!(ctx, "third")
      change!(ctx, :open)
      admit!(ctx, "third", "later")
      assert deliver(ctx) == :delivered
      refuse!(ctx)
      assert deliver(ctx) == {:refused, "policy_malformed"}
      # No baseline has this one yet, and it is not of that agent.
      other = %Source{kind: :repository, address: "example.com/fixture/next"}

      run(ctx, fn ->
        {:ok, project} = Projects.open(ctx.uid, other, "next", "agent:claude")
        {:ok, _} = StoreFixtures.opened(project.id)
      end)

      access!(ctx)
      outside = {:refused, "policy_outside_baseline"}
      assert agree(ctx, "third") == {:error, {:agreement, outside}}
      assert agreements(ctx, "third") == ["refused"]
      assert codes(ctx, "third") == ["policy_outside_baseline"]
      assert reach(ctx, "third", "look") == %{"agents" => "working", "later" => "refused"}
      assert reach(ctx, "claude", "look")["next"] == "waiting"

      # An agreement that waits is told so and ends, whatever others are refused.
      admit!(ctx, "codex", "later")
      reader!(ctx, "fourth")
      admit!(ctx, "fourth", "next")
      assert agree_within(ctx, "fourth", 6_500) == {:error, {:agreement, elem(@pending, 1)}}
      assert agreements(ctx, "fourth") == ["refused"]
      assert codes(ctx, "fourth") == ["policy_baseline_pending"]
      assert reach(ctx, "codex", "look") == %{"agents" => "working", "later" => "refused"}
    end

    test "keeps what the one before it had", ctx do
      # exOS still names `builds`, and refuses the baseline that has `later` too.
      change!(ctx, :open)
      assert deliver(ctx) == :delivered
      refuse!(ctx)
      assert deliver(ctx) == {:refused, "policy_malformed"}
      change!(ctx, :close)
      assert deliver(ctx) == {:refused, "policy_malformed"}
      close!(ctx, "later")
      finish!(ctx)
      assert has(ctx, {:project, "builds"}) == {false, false}
      assert has(ctx, {:project, "later"}) == {false, false}
    end
  end

  test "a name in the owner's document puts nothing into the baseline", ctx do
    change!(ctx, :close)
    finish!(ctx)
    # From a data disk of before the project was closed.
    old = update_in(document(ctx), ["approvers", Access.at(0), "namespaces"], &(&1 ++ ["builds"]))
    ExOSPolicy.set(ctx.policy, current: old, used: used(old))
    agents!(ctx)
    for _ <- 1..2, do: assert(deliver(ctx) == :active)
    assert has(ctx, {:project, "builds"}) == {false, true}
    assert waiting(ctx) == []
  end

  test "an agreement without names of images never gets another version", ctx do
    # As all were before the command for images.
    run(ctx, fn -> Repo.update_all(Grant, set: [images: []]) end)
    change!(ctx, :replace)
    finish!(ctx)
    assert images(ctx) == prints(~w(b))
    assert bounds(ctx)["images"] == prints(~w(b c d))
  end

  # What a data disk of before the change brings back, and what the agent has then:
  # its projects, its images and its limits.
  @since %{
    "a project was closed" => {:close, {["agents"], ~w(a b), @config}},
    "an image was removed" => {:remove, {["agents", "builds"], ~w(a), @config}},
    "an image was updated" => {:replace, {["agents", "builds"], ~w(b c d), @config}},
    "the VM was made smaller" => {{:resize, @smaller}, {["agents", "builds"], ~w(a b), @smaller}}
  }

  describe "a data disk from before" do
    for {title, {change, has}} <- @since do
      test "#{title}: the agent keeps its token, and exOS gets a narrower entry", ctx do
        old = document(ctx)
        kept = kept(ctx)
        change!(ctx, unquote(Macro.escape(change)))
        finish!(ctx)
        bounds = ExOSPolicy.bounds(ctx.policy)
        restore!(ctx, old)
        assert "grants/macus:changes:claude:1" in beyond(ctx)

        agents!(ctx)
        narrowed!(ctx, kept, unquote(Macro.escape(has)))
        # Nobody else is in it, and the baseline names no agent at all.
        assert changes(ctx)["principals"] == ["agent:claude"]
        assert Enum.all?(ExOSPolicy.bounds(ctx.policy)["grants"], &(&1["principals"] == []))
        # The baseline is the same one, and another round finds nothing to do.
        assert ExOSPolicy.bounds(ctx.policy) == bounds
        counts = counts(ctx)
        finish!(ctx)
        assert counts(ctx) == counts
      end

      test "#{title}, while the baseline still allows it", ctx do
        # An entry of the owner for somebody else keeps all of it in the baseline.
        mine = %{changes(ctx) | "id" => "mine", "principals" => ["agent:other"]}
        write!(ctx, &%{&1 | "grants" => &1["grants"] ++ [mine]})
        old = document(ctx)
        kept = kept(ctx)
        change!(ctx, unquote(Macro.escape(change)))
        finish!(ctx)
        restore!(ctx, old)
        assert beyond(ctx) == []

        agents!(ctx)
        narrowed!(ctx, kept, unquote(Macro.escape(has)))
        assert mine in document(ctx)["grants"]
      end

      for fault <- [:grants_lost, :grants_unavailable, :grants_held, :refused] do
        test "#{title}: #{fault}, and a stop of the server", ctx do
          old = document(ctx)
          kept = kept(ctx)
          change!(ctx, unquote(Macro.escape(change)))
          finish!(ctx)
          restore!(ctx, old)
          fault!(ctx, unquote(fault))

          # At no time exOS has more than the old entry or than the new one.
          for _ <- 1..2 do
            agents!(ctx)
            restart!(ctx)
            assert changes(ctx)["namespaces"] -- ["agents", "builds"] == []
            assert kept(ctx) == kept
          end

          fault!(ctx, nil)
          ExOSPolicy.arrive(ctx.policy)
          assert kept(ctx) == kept
          for _ <- 1..2, do: agents!(ctx)
          narrowed!(ctx, kept, unquote(Macro.escape(has)))
        end
      end
    end

    test "all of them at once, in one document", ctx do
      old = document(ctx)
      kept = kept(ctx)
      for change <- [:close, :replace, {:resize, @smaller}], do: change!(ctx, change)
      finish!(ctx)
      change!(ctx, :remove)
      finish!(ctx)
      restore!(ctx, old)
      before = counts(ctx).documents
      agents!(ctx)
      assert counts(ctx).documents == before + 1
      narrowed!(ctx, kept, {["agents"], ~w(c d), @smaller})
    end

    test "gives nothing more in the document that narrows, and the rest after it", ctx do
      # Since then the owner has added an image and made the VM larger.
      old = document(ctx)
      kept = kept(ctx)
      change!(ctx, :close)
      change!(ctx, {:resize, @larger})

      run(ctx, fn ->
        "fedora/44" |> image!() |> version!("f")
        owner = Actor.owner(ctx.uid)
        names = ["alpine/3.23", "debian/13", "fedora/44"]
        {:ok, _} = Governed.transition(agreement(), owner, "widen", %{images: names})
      end)

      finish!(ctx)
      restore!(ctx, old)
      ExOSPolicy.set(ctx.policy, put: :held)
      agents!(ctx)
      [held] = Agent.get(ctx.policy, & &1.held)
      [entry] = for %{"id" => "macus:changes:" <> _} = e <- Jason.decode!(held)["grants"], do: e
      assert entry == %{changes(ctx) | "namespaces" => ["agents"]}

      ExOSPolicy.set(ctx.policy, put: :answered)
      ExOSPolicy.arrive(ctx.policy)
      agents!(ctx)
      narrowed!(ctx, kept, {["agents"], ~w(a b f), @larger})
    end

    test "is one comparison also if more follows", ctx do
      old = document(ctx)
      kept = kept(ctx)
      change!(ctx, :close)
      change!(ctx, {:resize, @larger})
      finish!(ctx)
      restore!(ctx, old)
      before = counts(ctx).documents
      agents!(ctx)
      assert counts(ctx).documents == before + 2
      narrowed!(ctx, kept, {["agents"], ~w(a b), @larger})
    end

    test "a project was opened: changes there need the owner, and reads do not", ctx do
      old = document(ctx)
      change!(ctx, :open)
      finish!(ctx)
      assert allowed(ctx, "claude") == ["agents", "builds", "later"]
      kept = kept(ctx)
      restore!(ctx, old)
      for _ <- 1..2, do: agents!(ctx)
      narrowed!(ctx, kept, {["agents", "builds"], ~w(a b), @config})
      assert reach(ctx, "claude", "look")["later"] == "working"
      assert reach(ctx, "claude", "changes")["later"] == "refused"

      with_access(ctx, fn -> connect!(ctx, "claude", true) end)
      assert allowed(ctx, "claude") == ["agents", "builds", "later"]
      assert reach(ctx, "claude", "changes")["later"] == "working"
      safe!(ctx)
    end

    test "while another baseline is on its way", ctx do
      old = document(ctx)
      kept = kept(ctx)
      change!(ctx, :close)
      finish!(ctx)
      # exOS has not read the one for the larger VM yet.
      change!(ctx, {:resize, @larger})
      assert deliver(ctx) != :active
      restore!(ctx, old)
      agents!(ctx)
      narrowed!(ctx, kept, {["agents"], ~w(a b), @config})
      finish!(ctx)
      narrowed!(ctx, kept, {["agents"], ~w(a b), @larger})
    end

    test "an agent was removed: it goes from exOS and gets nothing", ctx do
      old = document(ctx)
      run(ctx, fn -> {:ok, _} = Agents.remove(ctx.uid, "codex") end)
      change!(ctx, :close)
      finish!(ctx)
      restore!(ctx, old)
      kept = kept(ctx)
      agents!(ctx)
      assert ExOSPolicy.allowed(ctx.policy, "agent:codex") == []
      refute Enum.any?(document(ctx)["grants"], &("agent:codex" in &1["principals"]))
      narrowed!(ctx, kept, {["agents"], ~w(a b), @config})
    end
  end

  describe "while exOS has not confirmed the narrower entry" do
    test "Macus signs nothing for the agent that has a closed project there", ctx do
      old = document(ctx)
      change!(ctx, :close)
      finish!(ctx)
      restore!(ctx, old)
      refute outstanding?(ctx, "claude")
      ExOSPolicy.set(ctx.policy, put: {:refused, 503, "policy_unavailable"})
      agents!(ctx)
      assert outstanding?(ctx, "claude")
      refute outstanding?(ctx, "codex")
      assert run(ctx, &Grants.closing/0) == ["builds"]
      # Also after a stop, and if nobody knows what became of the document.
      restart!(ctx)
      ExOSPolicy.set(ctx.policy, put: :held)
      agents!(ctx)
      assert outstanding?(ctx, "claude")
      ExOSPolicy.set(ctx.policy, put: :answered)
      agents!(ctx)
      refute outstanding?(ctx, "claude")
      assert run(ctx, &Grants.closing/0) == []
    end
  end

  test "a project that a document on its way still has stays in the record", ctx do
    # The disk is from before the agent got `builds`.
    mine? = &("agent:claude" in &1["principals"])
    before = &if(mine?.(&1), do: %{&1 | "namespaces" => ["agents"]}, else: &1)
    old = changed(document(ctx), Enum.map(document(ctx)["grants"], before))
    kept = kept(ctx)

    # A document with `builds` is on its way.
    connect_later!(ctx)
    ExOSPolicy.set(ctx.policy, put: :held)
    agents!(ctx)
    restore!(ctx, old)
    agents!(ctx)
    assert run(ctx, fn -> agreement().projects end) |> Enum.sort() == ["agents", "builds"]

    # So Macus signs nothing for the agent once the project is closed.
    change!(ctx, :close)
    assert outstanding?(ctx, "claude")
    agents!(ctx)
    assert outstanding?(ctx, "claude")
    ExOSPolicy.set(ctx.policy, put: :answered)
    ExOSPolicy.arrive(ctx.policy)
    agents!(ctx)
    narrowed!(ctx, kept, {["agents"], ~w(a b), @config})
  end

  describe "the access ends, and the owner has to agree again," do
    setup ctx do
      old = document(ctx)
      change!(ctx, :close)
      finish!(ctx)
      %{old: old, entry: changes(ctx)}
    end

    test "without the agreement in the store", ctx do
      :ok = drop_store!(ctx)
      StoreFixtures.projects!(ctx.state, ctx.uid, ["agents", "builds"])
      renew!(ctx)
      run(ctx, fn -> {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos") end)
      restore!(ctx, ctx.old)
      agents!(ctx)
      ended!(ctx, ["agents"])
    end

    test "with one for an earlier route", ctx do
      run(ctx, fn ->
        {:ok, _} = WorkloadRoutes.change(ctx.uid, "direct")
        {:ok, _} = WorkloadRoutes.change(ctx.uid, "exos")
      end)

      restore!(ctx, ctx.old)
      for _ <- 1..2, do: agents!(ctx)
      ended!(ctx)
    end

    for {name, change} <- [
          {"a token that was taken back", :revoke},
          {"a token whose time is over", :expire}
        ] do
      test "with #{name}", ctx do
        end_token!(ctx, unquote(change))
        restore!(ctx, ctx.old)
        for _ <- 1..2, do: agents!(ctx)
        ended!(ctx)
      end
    end

    for {name, change} <- [
          {"token ends", :expire},
          {"route changes", :route},
          {"agreement turns out to be for another route", :agreement}
        ] do
      test "if the #{name} while exOS is asked", ctx do
        restore!(ctx, ctx.old)
        handler = ExOSPolicy.handler(ctx.policy)
        test = self()

        router!(ctx, fn request ->
          answer = handler.(request)
          # After Macus has looked at its tokens.
          if request.method == "GET", do: end_token!(ctx, unquote(change))
          if request.method == "PUT", do: send(test, {:sent, Jason.decode!(request.body)})
          answer
        end)

        agents!(ctx)
        # Not even for a moment exOS got a narrower entry.
        assert_received {:sent, document}
        refute_entry(document)
        assert allowed(ctx, "claude") == []
        router!(ctx, handler)
        run(ctx, fn -> WorkloadRoutes.change(ctx.uid, "exos") end)
        for _ <- 1..2, do: agents!(ctx)
        ended!(ctx)
      end
    end

    test "without an entry in exOS", ctx do
      restore!(ctx, without(ctx.old))
      for _ <- 1..2, do: agents!(ctx)
      ended!(ctx)
    end

    test "with an entry of an earlier agreement", ctx do
      run(ctx, fn -> {:ok, _} = Agents.remove(ctx.uid, "claude") end)
      agents!(ctx)

      # The same name, and the same number of the entry.
      with_access(ctx, fn ->
        connect!(ctx, "claude", false)
        StoreFixtures.access!(ctx.state, ctx.uid, "claude", ["agents"])
        connect!(ctx, "claude", true)
      end)

      finish!(ctx)
      assert changes(ctx)["id"] == ctx.entry["id"]
      present = document(ctx)
      restore!(ctx, ctx.old)
      for _ <- 1..2, do: agents!(ctx)
      ended!(ctx)

      # One of the present agreement is none.
      assert present["revision"] > ctx.old["revision"]
      assert allowed(ctx, "claude") == ["agents"]
      present = document(ctx)
      change!(ctx, :open)
      finish!(ctx)
      kept = kept(ctx)
      restore!(ctx, present)
      agents!(ctx)
      assert kept(ctx) == kept
    end

    for {name, change} <- [
          {"that names another agent", %{"principals" => ["agent:other"]}},
          {"that names another agent too", %{"principals" => ["agent:claude", "agent:other"]}},
          {"without its operation", %{"operations" => ["incus_instance_delete"]}},
          {"without any operation", %{"operations" => []}}
        ] do
      test "with an entry #{name}", ctx do
        # Both as it would be today and with what goes too far.
        for entry <- [ctx.entry, %{ctx.entry | "namespaces" => ["agents", "builds"]}] do
          entry = Map.merge(entry, unquote(Macro.escape(change)))
          old = without(ctx.old)
          restore!(ctx, %{old | "grants" => old["grants"] ++ [entry]})
          for _ <- 1..2, do: agents!(ctx)
          refute Enum.any?(document(ctx)["grants"], &("agent:other" in &1["principals"]))
          ended!(ctx)
        end
      end
    end

    # Changes are gone, the reads are there, and the same command brings it back.
    defp ended!(ctx, projects \\ ["agents"]) do
      assert allowed(ctx, "claude") == []
      refute Enum.any?(document(ctx)["grants"], &match?(%{"id" => "macus:changes:" <> _}, &1))
      refute run(ctx, fn -> Grants.agreed?("agent:claude") end)
      refute outstanding?(ctx, "claude")
      # Nothing of it comes back by itself.
      for _ <- 1..2, do: agents!(ctx)
      assert allowed(ctx, "claude") == []

      with_access(ctx, fn ->
        connect!(ctx, "claude", false)
        StoreFixtures.access!(ctx.state, ctx.uid, "claude", projects)
        connect!(ctx, "claude", true)
      end)

      assert allowed(ctx, "claude") == projects
      assert beyond(ctx) == []
    end
  end

  describe "without any project left" do
    for fault <- [nil, :grants_lost, :grants_held] do
      test "the entry goes and the agreement stays: #{inspect(fault)}", ctx do
        old = document(ctx)
        kept = kept(ctx)
        for name <- ["agents", "builds"], do: dismiss!(ctx, "claude", name)
        agents!(ctx)
        assert allowed(ctx, "claude") == []
        restore!(ctx, old)
        fault!(ctx, unquote(fault))
        agents!(ctx)
        restart!(ctx)
        fault!(ctx, nil)
        ExOSPolicy.arrive(ctx.policy)
        for _ <- 1..2, do: agents!(ctx)
        refute Enum.any?(document(ctx)["grants"], &("agent:claude" in &1["principals"]))
        assert kept(ctx) == kept
        assert run(ctx, fn -> agreement().projects end) == []

        # The next project brings it back to exOS, with the same token.
        admit!(ctx, "claude", "agents")
        finish!(ctx)
        narrowed!(ctx, kept, {["agents"], ~w(a b), @config})
      end

      test "it also stays if the agent has another project: #{inspect(fault)}", ctx do
        # The disk is from before the agent got `agents`, and `builds` was closed since.
        mine? = &("agent:claude" in &1["principals"])
        before = &if(mine?.(&1), do: %{&1 | "namespaces" => ["builds"]}, else: &1)
        old = changed(document(ctx), Enum.map(document(ctx)["grants"], before))

        kept = kept(ctx)
        change!(ctx, :close)
        finish!(ctx)
        restore!(ctx, old)
        fault!(ctx, unquote(fault))
        agents!(ctx)
        restart!(ctx)
        fault!(ctx, nil)
        ExOSPolicy.arrive(ctx.policy)
        for _ <- 1..3, do: agents!(ctx)
        # Macus makes no entry from what it remembers.
        assert allowed(ctx, "claude") == []
        assert kept(ctx) == kept
        assert reach(ctx, "claude", "look") == %{"agents" => "working"}
        assert reach(ctx, "claude", "changes") == %{"agents" => "refused"}

        with_access(ctx, fn -> connect!(ctx, "claude", true) end)
        assert allowed(ctx, "claude") == ["agents"]
        safe!(ctx)
      end
    end
  end

  describe "an entry of the owner beyond the baseline" do
    setup ctx do
      mine = %{changes(ctx) | "id" => "mine", "principals" => ["agent:other"]}
      plain = document(ctx)
      old = changed(plain, plain["grants"] ++ [mine])
      %{old: old, mine: mine, kept: kept(ctx)}
    end

    test "does not make the baseline longer, and is named until it is corrected", ctx do
      for change <- [:close, :remove, {:resize, @smaller}], do: change!(ctx, change)
      finish!(ctx)
      bounds = ExOSPolicy.bounds(ctx.policy)
      assert outside(ctx) == []
      restore!(ctx, ctx.old)

      # exOS refuses each document of Macus. Nothing opens and nothing is signed for the
      # agent that has a closed project there. It keeps its token and its agreement.
      for _ <- 1..3 do
        agents!(ctx)
        assert deliver(ctx) == :active
      end

      assert ExOSPolicy.bounds(ctx.policy) == bounds
      assert document(ctx) == ctx.old
      assert outstanding?(ctx, "claude")
      assert kept(ctx) == ctx.kept
      assert waiting(ctx) == []

      assert outside(ctx) == [
               {"project", "builds", ["grants/mine"]},
               {"image", print("b"), ["grants/mine"]},
               {"limit", "cpu", ["grants/mine"]},
               {"limit", "disk_bytes", ["grants/mine"]},
               {"limit", "memory_bytes", ["grants/mine"]}
             ]

      assert "grants/mine" in beyond(ctx)

      # After a part of it is corrected, only the rest is named.
      partly = %{ctx.mine | "namespaces" => ["agents"], "limits" => limits_of(@smaller)}
      restore!(ctx, edited(ctx, partly, 1))
      agents!(ctx)
      assert outside(ctx) == [{"image", print("b"), ["grants/mine"]}]

      restore!(ctx, edited(ctx, %{partly | "images" => prints(~w(a))}, 2))
      agents!(ctx)
      assert outside(ctx) == []
      assert beyond(ctx) == []
      has!(ctx, ctx.kept, {["agents"], ~w(a), @smaller})
    end

    test "can be an approver, also with a lost store", ctx do
      :ok = drop_store!(ctx)
      StoreFixtures.projects!(ctx.state, ctx.uid)
      renew!(ctx)
      # Macus has not looked yet.
      assert outside(ctx) == []
      run(ctx, fn -> {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos") end)
      agents!(ctx)
      assert {"project", "builds", ["approvers/1"]} in outside(ctx)
      assert "approvers/1" in beyond(ctx)
    end
  end

  # exOS has `document` again, as after a restored data disk.
  defp restore!(ctx, document),
    do: ExOSPolicy.set(ctx.policy, current: document, used: used(document))

  # Another one from that time. Macus did not send exactly this one, so it has no
  # approver entry for the closed project, which would be the owner's.
  defp changed(document, grants),
    do: %{document | "grants" => grants, "approvers" => Enum.take(document["approvers"], 1)}

  # Without what the agent may ask for.
  defp without(document),
    do: changed(document, Enum.reject(document["grants"], &(&1["operations"] == [@create])))

  # The restored document with another entry of the owner, as they would correct it.
  defp edited(ctx, mine, more) do
    old = ctx.old
    grants = List.delete(old["grants"], ctx.mine) ++ [mine]
    %{old | "grants" => grants, "revision" => old["revision"] + more}
  end

  # What the agent keeps: its tokens, and the agreement in force.
  defp kept(ctx), do: {tokens(ctx, "claude"), run(ctx, fn -> agreement().id end)}

  defp agreement do
    Repo.one!(
      from g in Grant,
        where: g.principal == "agent:claude" and g.access == "changes",
        where: g.current_state == "active"
    )
  end

  # The entry of the agent has exactly this, and nothing else is different for it.
  defp narrowed!(ctx, kept, has) do
    safe!(ctx)
    has!(ctx, kept, has)
  end

  defp has!(ctx, kept, {projects, images, config}) do
    assert kept(ctx) == kept
    assert allowed(ctx, "claude") == projects
    assert images(ctx) == prints(images)
    assert limits(ctx) == limits_of(config)
    assert run(ctx, fn -> agreement().projects end) |> Enum.sort() == projects
    refute outstanding?(ctx, "claude")
    for project <- projects, do: assert(reach(ctx, "claude", "changes")[project] == "working")
  end

  defp limits_of(config) do
    %{
      "cpu" => config["cpu_count"],
      "memory_bytes" => (config["memory_mib"] - 1024) * 1_048_576,
      "disk_bytes" => div(config["data_disk_gib"] * @gib * 3, 4)
    }
  end

  defp outstanding?(ctx, name),
    do: run(ctx, fn -> Grants.outstanding?("agent:" <> name) end)

  defp beyond(ctx), do: Enum.map(ExOSPolicy.beyond(ctx.policy), & &1["entry"])

  # What status is to name.
  defp outside(ctx) do
    for %{kind: kind, value: value, entries: entries} <- run(ctx, &ExOSBaselines.outside/0),
        do: {kind, value, entries}
  end

  defp refute_entry(document) do
    refute Enum.any?(document["grants"], &match?(%{"id" => "macus:changes:claude" <> _}, &1))

    receive do
      {:sent, document} -> refute_entry(document)
    after
      0 -> :ok
    end
  end

  # As if the check of the store before had not seen it.
  defp end_token!(ctx, :agreement) do
    run(ctx, fn ->
      claude = from g in Grant, where: g.principal == "agent:claude" and g.access == "changes"
      Repo.update_all(claude, set: [route_count: 99])
    end)
  end

  defp end_token!(ctx, how) do
    run(ctx, fn ->
      for token <- Repo.all(from t in BearerToken, where: t.principal == "agent:claude"),
          token.current_state == "active" do
        case how do
          :revoke ->
            {:ok, _, _} = BearerTokens.revoke(ctx.uid, token.token_id)

          :expire ->
            Repo.update!(Ecto.Changeset.change(token, expires_at: ~U[2026-01-01 00:00:00Z]))

          :route ->
            {:ok, _} = WorkloadRoutes.change(ctx.uid, "direct")
        end
      end
    end)
  end

  # Another one behind the same socket.
  defp router!(ctx, handler) do
    _ = stop_supervised(ExOSRouter)
    File.rm!(ctx.router[:path])
    start_supervised!({ExOSRouter, [{:handler, handler} | ctx.router]})
  end

  # What a row needs before it, so that the agreement names the images.
  defp ready!(ctx, change) when change in [:update, :replace] do
    run(ctx, fn ->
      grant =
        Repo.one!(from g in Grant, where: g.access == "changes" and g.current_state == "active")

      owner = Actor.owner(ctx.uid)

      {:ok, _} =
        Governed.transition(grant, owner, "widen", %{images: ["debian/13", "alpine/3.23"]})
    end)
  end

  defp ready!(_ctx, _change), do: :ok

  defp change!(ctx, {:resize, config}), do: BaselineAppliance.set!(ctx.vm, config: config)

  defp change!(ctx, :open) do
    address = %Source{kind: :repository, address: "example.com/fixture/later"}

    run(ctx, fn ->
      {:ok, project} = Projects.open(ctx.uid, address, "later", "agent:claude")
      {:ok, _} = StoreFixtures.opened(project.id)
    end)
  end

  defp change!(ctx, :close), do: close!(ctx, "builds")

  defp change!(ctx, :update), do: run(ctx, fn -> take!("debian/13", "c") end)

  # Two newer versions of one image, so the first one is not even the one before.
  defp change!(ctx, :replace) do
    run(ctx, fn ->
      take!("debian/13", "c")
      take!("debian/13", "d")
    end)
  end

  defp change!(ctx, :remove) do
    run(ctx, fn ->
      image = Repo.get_by!(Image, name: "alpine/3.23")
      {:ok, _} = Governed.transition(image, Actor.owner(ctx.uid), "remove")
    end)
  end

  defp dismiss!(ctx, agent, name) do
    run(ctx, fn ->
      project = Repo.get_by!(Project, name: name, current_state: "active")
      {:ok, _} = Projects.dismiss(ctx.uid, {project.id, project.revision}, "agent:" <> agent)
    end)
  end

  defp close!(ctx, name) do
    run(ctx, fn ->
      project = Repo.get_by!(Project, name: name, current_state: "active")
      {:ok, _} = Projects.close(ctx.uid, {project.id, project.revision})
    end)
  end

  defp fault!(ctx, fault) do
    BaselineAppliance.set!(ctx.vm,
      put: Map.get(%{baseline_lost: :lost, baseline_gone: %{raw: ""}}, fault, :ok)
    )

    puts = %{
      grants_lost: :lost,
      grants_unavailable: :unavailable,
      grants_held: :held,
      refused: {:refused, 409, "policy_busy"}
    }

    ExOSPolicy.set(ctx.policy, put: Map.get(puts, fault, :answered))
  end

  # Both processes in turn until nothing changes. Returns `has/2` after each step.
  defp finish!(ctx, thing \\ {:project, "agents"}, stop \\ :nothing) do
    seen =
      for _ <- 1..5, step <- [:agents, :baseline, :look] do
        if stop == :server, do: restart!(ctx)

        # exOS starts again, before a delivery without the file.
        if stop == :vm do
          if step != :look, do: BaselineAppliance.new_root!(ctx.vm)
          BaselineAppliance.run!(ctx.vm, "vz")
          look(ctx)
        end

        step!(ctx, step, thing)
      end

    refute run(ctx, &Grants.unsettled?/0)
    refute run(ctx, &ExOSBaselines.shorter?/0)
    assert deliver(ctx) == :active
    assert outcome(ctx) == :ok
    seen
  end

  defp step!(ctx, step, thing \\ {:project, "agents"}) do
    case step do
      :agents -> agents!(ctx)
      :baseline -> deliver(ctx)
      :look -> look(ctx)
    end

    safe!(ctx)
    has(ctx, thing)
  end

  # Nothing is beyond the baseline, and the agent has its token, its agreement and
  # its changes in the project that no test closes. The owner can approve them.
  defp safe!(ctx) do
    assert ExOSPolicy.beyond(ctx.policy) == []
    assert outside(ctx) == []
    # Nor did Macus ever try it.
    assert "policy_outside_baseline" not in answers(ctx)
    assert run(ctx, fn -> Grants.agreed?("agent:claude") end)
    assert run(ctx, fn -> Grants.may_change?("agent:claude", DateTime.utc_now()) end)
    assert ExOSPolicy.writes?(ctx.policy, claims("claude"), @create, "agents")

    assert Enum.any?(document(ctx)["approvers"], &("agents" in &1["namespaces"]))
  end

  # Whether the baseline in force and the owner grants have `thing`.
  defp has(ctx, {:project, name}) do
    named? = fn document ->
      Enum.any?(document["grants"] ++ document["approvers"], &(name in (&1["namespaces"] || [])))
    end

    {named?.(ExOSPolicy.bounds(ctx.policy)), named?.(document(ctx))}
  end

  defp has(ctx, {:image, letter}),
    do: {print(letter) in bounds(ctx)["images"], print(letter) in images(ctx)}

  defp has(ctx, {:limit, name, value}),
    do: {bounds(ctx)["limits"][name] >= value, limits(ctx)[name] >= value}

  defp bounds(ctx) do
    %{"grants" => [_, creates]} = ExOSPolicy.bounds(ctx.policy)
    creates
  end

  defp images(ctx), do: Enum.sort(changes(ctx)["images"])
  defp limits(ctx), do: changes(ctx)["limits"]

  defp changes(ctx) do
    [entry | _] =
      for %{"id" => "macus:changes:claude:" <> _} = e <- document(ctx)["grants"], do: e

    entry
  end

  defp document(ctx), do: ExOSPolicy.document(ctx.policy)

  defp allowed(ctx, name) do
    for {@create, project} <- ExOSPolicy.allowed(ctx.policy, "agent:" <> name), do: project
  end

  defp claims(name),
    do: %{"principal" => "agent:" <> name, "gateway" => "macus", "target" => "local"}

  defp owner do
    %{
      "principals" => ["macus:owner"],
      "targets" => ["local"],
      "operations" => [@create],
      "namespaces" => []
    }
  end

  # The owner's own document, with the next revision, as another client would send it.
  defp write!(ctx, change) do
    document = change.(document(ctx))
    document = %{document | "revision" => document["revision"] + 1}
    ExOSPolicy.set(ctx.policy, current: document, used: used(document))
    assert ExOSPolicy.beyond(ctx.policy) == []
  end

  defp used(document), do: {document["revision"], ExOSPolicy.digest(document)}

  # As the owner's status has it.
  defp waiting(ctx) do
    conn =
      Plug.Test.conn(:get, "/control/exos")
      |> Macus.Control.Router.call(%{store: ctx.store})

    assert conn.status == 200
    Jason.decode!(conn.resp_body)["baseline_waiting"]
  end

  # The codes with which documents of Macus were refused or lost.
  defp answers(ctx) do
    run(ctx, fn -> for e <- Repo.all(Event.of(OwnerGrant)), do: e.metadata.comment end)
  end

  defp counts(ctx) do
    run(ctx, fn ->
      %{
        documents: Repo.aggregate(from(g in OwnerGrant, where: g.from_macus), :count),
        baselines: Repo.aggregate(ExOSBaseline, :count),
        seen: Repo.aggregate(Event.of(OwnerGrant), :count)
      }
    end)
  end

  defp refuse!(ctx) do
    bytes = List.last(BaselineAppliance.baselines(ctx.vm))

    report =
      BaselineAppliance.fixture("refused", %{
        ["target"] => "vz",
        ["document", "sha256"] => BaselineAppliance.sha256(bytes),
        ["document", "reason"] => "policy_malformed",
        ["highest_revision"] => 0
      })

    BaselineAppliance.set!(ctx.vm, report: report)
  end

  defp deliver(ctx), do: BaselineDelivery.bring_in_line(ctx.state, ctx.runtime)

  # exOS reads the file. A baseline that it takes is in force for the owner grants.
  defp look(ctx) do
    BaselineAppliance.look(ctx.vm)

    with file when file != nil <- BaselineAppliance.get(ctx.vm, :file),
         %{"document" => %{"state" => "active"}} <- BaselineAppliance.get(ctx.vm, :report),
         do: ExOSPolicy.set(ctx.policy, baseline: Jason.decode!(file))

    :ok
  end

  # One start of the process, with its check, and its stop.
  defp agents!(ctx), do: with_access(ctx, fn -> :ok end)

  defp outcome(ctx) do
    %{outcome: outcome} = access!(ctx)
    :ok = stop_supervised(OwnerGrantsDelivery)
    outcome
  end

  defp with_access(ctx, fun) do
    access!(ctx)
    result = fun.()
    :ok = stop_supervised(OwnerGrantsDelivery)
    result
  end

  defp access!(ctx) do
    client = {__MODULE__, :client, [ctx.client]}
    opts = [state: ctx.state, uid: ctx.uid, client: client, interval_ms: 3_600_000]
    {OwnerGrantsDelivery, opts} |> start_supervised!() |> :sys.get_state()
  end

  # An agent with reads in `agents` alone.
  defp reader!(ctx, name) do
    run(ctx, fn -> {:ok, _, _} = Agents.add(ctx.uid, name, false, []) end)
    admit!(ctx, name, "agents")
  end

  defp admit!(ctx, name, project) do
    run(ctx, fn ->
      project = Repo.get_by!(Project, name: project, current_state: "active")
      {:ok, _} = Projects.admit(ctx.uid, {project.id, project.revision}, "agent:" <> name)
    end)
  end

  defp agree(ctx, name),
    do: run(ctx, fn -> OwnerGrantsDelivery.add(ctx.state, ctx.uid, name, true, []) end)

  # As `agree/2` with less time.
  defp agree_within(ctx, name, ms) do
    [{pid, _}] = Registry.lookup(Store.registry(), {OwnerGrantsDelivery, gateway(ctx)})
    GenServer.call(pid, {:agree, name, [], System.monotonic_time(:millisecond) + ms}, 15_000)
  end

  # The states of the agreements to changes, oldest first.
  defp agreements(ctx, name) do
    run(ctx, fn ->
      Repo.all(
        from g in Grant,
          where: g.principal == ^("agent:" <> name) and g.access == "changes",
          order_by: g.id,
          select: g.current_state
      )
    end)
  end

  # With which codes an agreement was refused.
  defp codes(ctx, name) do
    run(ctx, fn ->
      for event <-
            Repo.all(
              from e in Event.of(Grant),
                join: g in Grant,
                on: g.id == e.record_id,
                where: g.principal == ^("agent:" <> name) and g.access == "changes",
                where: e.name == "refuse"
            ),
          do: event.metadata.comment
    end)
  end

  defp tokens(ctx, name),
    do:
      run(ctx, fn ->
        Repo.all(from t in BearerToken, where: t.principal == ^("agent:" <> name))
      end)

  defp reach(ctx, name, access) do
    run(ctx, fn ->
      OwnerGrantsDelivery.view({__MODULE__, :client, [ctx.client]}).reach.(
        "agent:" <> name,
        access
      )
    end)
  end

  # Another baseline is delivered and in force.
  defp renew!(ctx),
    do: assert({deliver(ctx), look(ctx), deliver(ctx)} == {:delivered, :ok, :active})

  defp connect!(ctx, name, changes) do
    run(ctx, fn ->
      {:ok, _token, client} = OwnerGrantsDelivery.add(ctx.state, ctx.uid, name, changes, [])
      {:ok, _, _} = Agents.complete(ctx.uid, name, client.bearer_token.token_id)
    end)
  end

  # Something that needs another document.
  defp connect_later!(ctx) do
    run(ctx, fn ->
      name = "more-#{System.unique_integer([:positive])}"
      {:ok, _, _} = Agents.add(ctx.uid, name, false, [])
      project = Repo.get_by!(Project, name: "agents", current_state: "active")
      {:ok, _} = Projects.admit(ctx.uid, {project.id, project.revision}, "agent:" <> name)
    end)
  end

  defp stop_store!(ctx) do
    for spec <- Store.child_specs(ctx.store),
        do: stop_supervised(Supervisor.child_spec(spec, []).id)

    assert Store.repo(ctx.state) == nil
  end

  defp restart!(ctx) do
    stop_store!(ctx)
    StoreFixtures.start!(ctx.state, ctx.uid)
  end

  defp drop_store!(ctx) do
    stop_store!(ctx)
    # SQLite removes some of them itself at that moment.
    for file <- Path.wildcard(Store.path(ctx.state) <> "*"), do: File.rm(file)
    refute File.exists?(Store.path(ctx.state))
    StoreFixtures.start!(ctx.state, ctx.uid)
    run(ctx, fn -> ExOSIdentity.adopt_host!("vz") end)
    :ok
  end

  defp gateway(ctx), do: Configuration.gateway_dir(ctx.state)

  defp eventually(fun, tries \\ 200) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(25) && eventually(fun, tries - 1)
    end
  end

  defp image!(name), do: created!(%Image{name: name}, "add")

  defp version!(image, letter) do
    %ImageVersion{
      agent_image_id: image.id,
      fingerprint: print(letter),
      released_at: ~U[2026-12-29 05:24:00.000000Z]
    }
    |> created!("copy")
    |> move!("take")
  end

  # As the command for images will do it.
  defp take!(name, letter) do
    image = Repo.get_by!(Image, name: name)

    ImageVersion
    |> Repo.get_by!(agent_image_id: image.id, current_state: "current")
    |> move!("replace")

    version!(image, letter)
  end

  defp created!(record, event) do
    record = Repo.insert!(record)
    {:ok, _} = Governed.created(record, Actor.system(), event)
    record
  end

  defp move!(record, event) do
    {:ok, record} = Governed.transition(record, Actor.system(), event)
    record
  end

  defp print(letter), do: String.duplicate(letter, 64)
  defp prints(letters), do: Enum.map(letters, &print/1)
  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
