defmodule Macus.Access.OpeningTest do
  @moduledoc """
  The opening of a project from the owner's yes to the end, with everything that takes part
  in it. Incus, the program for the certificate, the appliance and the policy of exOS are
  fixtures (`ProjectIncus`, `AccessProgram`, `BaselineAppliance`, `ExOSPolicy`), and no
  evidence about the real ones.

  Each step is one look of one process, which runs only for it. So between any two steps
  all of them were stopped. After every step `safe!/1` holds.
  """

  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Ecto.Query

  alias Macus.{Configuration, Incus, Repo, Store}

  alias Macus.Access.{
    Agents,
    Closing,
    Grants,
    Image,
    ImageVersion,
    Member,
    Members,
    Opening,
    Project,
    Projects,
    Request,
    Requests,
    Source
  }

  alias Macus.ExOS.{BaselineDelivery, Client, Key, OwnerGrantsDelivery, SeedDelivery}
  alias Macus.Store.{Actor, BearerToken, Event, ExOSBaselines, ExOSIdentity, Governed}
  alias Macus.Store.WorkloadRoutes

  alias Macus.TestSupport.{
    AccessProgram,
    BaselineAppliance,
    ExOSPolicy,
    ExOSRouter,
    ImageServer,
    PlannedCreates,
    ProjectIncus,
    StoreFixtures
  }

  @create "incus_instance_create"
  @claude "agent:claude"
  @codex "agent:codex"
  @macus %Source{kind: :repository, address: "github.com/secret-owner/macus"}
  @exos %Source{kind: :repository, address: "github.com/secret-owner/exos"}
  @image PlannedCreates.listed()
  @mark "user.macus.agent-project"
  @steps [:open, :list, :baseline, :look, :agents]
  @hour 3_600_000

  setup ctx do
    random = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    root = Path.join("/private/tmp", "mop-#{random}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    StoreFixtures.start!(state, uid)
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
    handler = ExOSPolicy.handler(policy)
    router = start_supervised!({ExOSRouter, path: path, seed: seed, handler: handler})
    program = start_supervised!(%{id: :program, start: {AccessProgram, :start_link, [key]}})
    AccessProgram.change(program, host: "vz")
    vm = BaselineAppliance.start!(state, &AccessProgram.answer(program, &1))
    BaselineAppliance.run!(vm, "vz")
    {:ok, runtime} = Macus.Runtime.Client.new(state, uid)
    {incus, owners} = ProjectIncus.start!(root)
    source = ProjectIncus.project(%{"images" => %{@image => ProjectIncus.image()}})
    ProjectIncus.reset!(incus, %{"default" => source})

    parts = %{
      state: state,
      uid: uid,
      key: key,
      client: client,
      policy: policy,
      router: router,
      program: program,
      vm: vm,
      runtime: runtime,
      incus: incus,
      owners: owners
    }

    run(parts, fn -> "debian/13" |> image!() |> version!(@image) end)
    for step <- [:baseline, :look, :baseline], do: one!(parts, step)
    agents = [{"claude", true}, {"codex", true}]

    # Both are connected before the switch. `claude` has both projects, `codex` has one.
    with_process(parts, :agents, fn ->
      for {name, changes} <- agents, do: connect!(parts, name, changes)
      StoreFixtures.access!(state, uid, "claude")
      StoreFixtures.access!(state, uid, "codex", ["agents"])

      unless ctx[:direct] do
        run(parts, fn -> {:ok, 1} = WorkloadRoutes.change(uid, "exos") end)
        for {name, changes} <- agents, do: connect!(parts, name, changes)
      end
    end)

    unless ctx[:direct], do: for(_ <- 1..3, step <- @steps, do: step!(parts, step))
    before = if ctx[:direct], do: nil, else: entries(document(parts), @codex)
    Map.merge(parts, %{before: before, sent: length(documents(parts))})
  end

  def client(client), do: {:ok, client}
  def signer(key), do: {:ok, %{host_id: "vz", gateway: "macus", keys: [key]}}

  # The owner's client, or none while the VM is off.
  def incus(program, client) do
    if AccessProgram.get(program, :runtime) == "ready", do: {:ok, client}, else: {:error, :off}
  end

  describe "an opening that the owner agreed to once" do
    for stop <- [:nothing, :server, :exos, :vm] do
      test "is finished, with a stop of #{stop} between any two steps", ctx do
        project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
        finish!(ctx, project, unquote(stop))
        finished!(ctx, project, [@claude])
        assert asked(ctx) == [{@claude, "approved"}]
      end

      test "is finished in any order, with a stop of #{stop}", ctx do
        project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")

        for _ <- 1..9, step <- Enum.reverse(@steps), do: step!(ctx, step, unquote(stop))
        settled!(ctx)
        finished!(ctx, project, [@claude])
        assert asked(ctx) == [{@claude, "approved"}]
      end
    end

    for {fault, title} <- [
          list: "the list",
          program: "the list, which the VM does not take",
          baseline: "the baseline",
          grants: "the owner grants",
          held: "the owner grants, which arrive later"
        ] do
      test "is finished after a lost answer to #{title}", ctx do
        project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
        fault!(ctx, unquote(fault))
        for _ <- 1..6, step <- @steps, do: step!(ctx, step)
        fault!(ctx, nil)
        ExOSPolicy.arrive(ctx.policy)
        safe!(ctx)
        finish!(ctx, project, :server)
        finished!(ctx, project, [@claude])
      end
    end

    for index <- 1..13, how <- [:before, :after] do
      test "is finished after the server stopped #{how} its request #{index} to Incus", ctx do
        project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
        ProjectIncus.stop_at!(ctx.incus, unquote(index), unquote(how))
        quiet!(ctx)
        {:ok, pid} = GenServer.start(Opening, opening(ctx))
        assert_receive :stopped
        Process.exit(pid, :kill)
        stop_supervised!(:registered)
        restart!(ctx)
        finish!(ctx, project, :nothing)
        finished!(ctx, project, [@claude])
      end
    end

    test "goes through its steps in the order of the design", ctx do
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")

      # What has the project: Incus, the certificate, the baseline, the owner grants, the agent.
      seen =
        for _ <- 1..7, step <- @steps do
          step!(ctx, step)
          has(ctx, "macus") ++ [record(ctx, project).current_state == "active"]
        end

      assert Enum.dedup(seen) ==
               for(n <- 1..5, do: for(m <- 1..5, do: m <= n))

      assert steps(ctx, project) == ~w(open make cover activate)
      # Nothing of that is a change for the owner.
      assert record(ctx, project).revision == 1
      # exOS got no seed, so it never started again.
      assert for({:seed, _} <- BaselineAppliance.sent(ctx.vm), do: :seed) == []
    end

    test "waits while one side does not have it, and says for which", ctx do
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      assert [%{waits_for: nil, problem: nil}] = run(ctx, fn -> Opening.status(ctx.state) end)

      for {step, side} <- [
            {:open, :certificate},
            {:list, :certificate},
            {:open, :baseline},
            {:baseline, :baseline},
            {:look, :baseline},
            {:baseline, :exos}
          ] do
        step!(ctx, step)
        # Without the next side nothing goes further, however often it looks.
        assert [%{project: %{id: id}, waits_for: waits_for, problem: nil}] = status(ctx)
        assert id == project.id
        assert status(ctx) |> hd() |> Map.fetch!(:waits_for) == waits_for
        if step != :list, do: assert(waits_for == side)
        refute run(ctx, fn -> Members.active?(record(ctx, project), @claude) end)
        assert told(ctx, "claude", "secret-owner/macus") == :waiting
      end

      step!(ctx, :agents)
      assert told(ctx, "claude", "secret-owner/macus") == :waiting
      assert status(ctx) == []
      assert told(ctx, "claude", "secret-owner/macus") == {:active, "macus"}
    end

    test "is not open while the certificate does not cover it any more", ctx do
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      until!(ctx, fn -> run(ctx, fn -> Members.confirmed?(project) end) end)
      # exOS would take a create now, and another start of the VM has no list.
      assert allowed?(ctx, "claude", "macus")
      AccessProgram.restart(ctx.program)
      assert AccessProgram.covered(ctx.program) == []
      for _ <- 1..3, do: step!(ctx, :open)
      assert [%{waits_for: :certificate}] = status(ctx)
      # A list from before is not enough, also if it covered the project.
      step!(ctx, :list)
      AccessProgram.change(ctx.program, skip: %{"macus" => "missing"})
      for _ <- 1..3, do: step!(ctx, :open)
      assert record(ctx, project).current_state == "opening"
      AccessProgram.change(ctx.program, skip: %{})
      finish!(ctx, project, :nothing)
      finished!(ctx, project, [@claude])
    end

    test "says which step in Incus did not succeed, and goes on when it can", ctx do
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      ProjectIncus.stop_at!(ctx.incus, 2, :refused)
      step!(ctx, :open)
      # The image is in no project of Incus.
      ProjectIncus.drop!(ctx.incus, ["default", "images", @image])
      assert [%{waits_for: :incus, problem: problem}] = status(ctx)
      assert problem == {{:image, "debian/13"}, :not_done}
      assert record(ctx, project).step == nil
      refute Enum.any?(has(ctx, "macus") |> tl())
      ProjectIncus.put!(ctx.incus, ["default", "images", @image], ProjectIncus.image())
      finish!(ctx, project, :nothing)
      finished!(ctx, project, [@claude])
    end

    test "is made again if an earlier data disk comes back before it is open", ctx do
      disk = disk(ctx)
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      until!(ctx, fn -> run(ctx, fn -> Members.confirmed?(project) end) end)
      restore!(ctx, disk)
      for _ <- 1..9, step <- @steps, do: step!(ctx, step)
      assert record(ctx, project).current_state == "active"
      assert AccessProgram.covered(ctx.program) |> Enum.member?("macus")
      assert made(ctx)["macus"]["config"][@mark] == "#{project.id}"
    end
  end

  test "a data disk from before an opening makes nothing again without the owner", ctx do
    disk = disk(ctx)
    project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
    finish!(ctx, project, :nothing)
    restore!(ctx, disk)
    AccessProgram.change(ctx.program, skip: %{"macus" => "missing"})
    log = length(ProjectIncus.writes(ctx.incus))
    for _ <- 1..4, step <- @steps, do: step!(ctx, step, :server)
    assert Map.keys(made(ctx)) == ["default"]
    assert length(ProjectIncus.writes(ctx.incus)) == log
    assert "macus" not in AccessProgram.covered(ctx.program)
    assert asked(ctx) == [{@claude, "approved"}]

    # Status names it.
    shown = with_process(ctx, :list, fn -> run(ctx, fn -> Incus.Access.show(ctx.state) end) end)
    assert %{"code" => "project_missing", "project" => "macus"} = hd(shown["problems"])

    # The owner closes it and opens it again.
    AccessProgram.change(ctx.program, skip: %{})
    seen = {project.id, record(ctx, project).revision}
    run(ctx, fn -> {:ok, _} = Opening.close(ctx.state, ctx.uid, seen) end)
    for _ <- 1..3, step <- @steps, do: step!(ctx, step)

    {:ok, again} =
      run(ctx, fn -> Opening.open(ctx.state, ctx.uid, @macus, "macus", @claude) end)

    assert again.id == project.id
    finish!(ctx, again, :nothing)
    finished!(ctx, again, [@claude])
  end

  describe "at the same time" do
    for stop <- [:nothing, :server, :vm] do
      test "two projects for two agents are opened, each for its own: #{stop}", ctx do
        # `codex` gets something here itself.
        ctx = %{ctx | before: nil}
        first = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
        step!(ctx, :open)
        second = ask_and_approve!(ctx, "codex", "secret-owner/exos", "exos")
        for _ <- 1..9, step <- @steps, do: step!(ctx, step, unquote(stop))
        settled!(ctx)
        finished!(ctx, first, [@claude])
        finished!(ctx, second, [@codex])
        assert writes(ctx, "claude") == ["agents", "builds", "macus"]
        assert writes(ctx, "codex") == ["agents", "exos"]
        assert made(ctx) |> Map.keys() |> Enum.sort() == ["default", "exos", "macus"]
      end

      test "a project is opened while another one closes: #{stop}", ctx do
        project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
        for step <- [:open, :list], do: step!(ctx, step, unquote(stop))
        close!(ctx, "builds")
        finish!(ctx, project, unquote(stop))
        finished!(ctx, project, [@claude])
        assert writes(ctx, "claude") == ["agents", "macus"]
        assert has(ctx, "builds") |> tl() == [false, false, false]
        assert run(ctx, fn -> Closing.waiting(ctx.state, ctx.uid) end) == []
      end
    end

    test "two that one agent asked for are opened", ctx do
      first = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      second = ask_and_approve!(ctx, "claude", "other/macus", "other-macus")
      for _ <- 1..9, step <- @steps, do: step!(ctx, step, :server)
      settled!(ctx)
      for project <- [first, second], do: finished!(ctx, project, [@claude])
      assert writes(ctx, "claude") == ["agents", "builds", "macus", "other-macus"]
    end

    test "one that cannot be made holds up no other one", ctx do
      first = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      step!(ctx, :open)
      ProjectIncus.put!(ctx.incus, ["macus", "config", "restricted"], "false")
      second = ask_and_approve!(ctx, "claude", "secret-owner/exos", "exos")
      for _ <- 1..6, step <- @steps, do: step!(ctx, step)
      assert record(ctx, second).current_state == "active"
      assert record(ctx, first).current_state == "opening"
      assert [%{problem: {:project, {:changed, "restricted"}}}] = status(ctx)
      refute allowed?(ctx, "claude", "macus")
    end
  end

  describe "a project in Incus that is not Macus's" do
    for {title, config} <- [
          {"without the mark", %{}},
          {"with another number", %{"user.macus.agent-project" => "999"}}
        ] do
      test "#{title} stays, and the owner is asked again with another name", ctx do
        config = unquote(Macro.escape(config))
        other = ProjectIncus.project(%{"config" => config, "other" => ["instances/web"]})
        [request] = ask!(ctx, "claude", "secret-owner/macus")
        assert name(ctx, @macus) == {:ok, "macus"}
        # It comes after the owner saw the name.
        ProjectIncus.put!(ctx.incus, ["macus"], other)
        first = approve!(ctx, request, "macus")
        for _ <- 1..3, step <- @steps, do: step!(ctx, step)

        assert record(ctx, first).current_state == "removed"
        assert made(ctx)["macus"] == other
        assert ProjectIncus.writes(ctx.incus) == []
        assert has(ctx, "macus") |> tl() == [false, false, false]
        assert [%{project: %{name: "macus"}, problem: {:project, :foreign}}] = status(ctx)

        # The agent does nothing for it, and its call makes no second request.
        assert told(ctx, "claude", "secret-owner/macus") == :waiting
        assert [request] = run(ctx, &Requests.waiting/0)
        assert %{principal: @claude, kind: "open"} = request
        assert name(ctx, @macus) == {:ok, "secret-owner-macus"}

        # No other address gets the earlier name, and the one of somebody else is no way.
        assert run(ctx, fn -> Projects.open(ctx.uid, @exos, "macus", @claude) end) ==
                 {:error, :changed}

        assert run(ctx, fn -> Opening.approve(ctx.state, ctx.uid, request.id, 1, "agents") end) ==
                 {:error, :changed}

        second = approve!(ctx, request, "secret-owner-macus")
        assert {second.id, second.name} == {first.id, "secret-owner-macus"}
        finish!(ctx, second, :nothing)
        finished!(ctx, second, [@claude])
        assert made(ctx)["macus"] == other
        assert status(ctx) == []
      end
    end

    test "in place of one that Macus made stays too, and the opening says so", ctx do
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      for step <- [:open, :list, :open], do: step!(ctx, step)
      other = ProjectIncus.project()
      ProjectIncus.put!(ctx.incus, ["macus"], other)
      for _ <- 1..3, step <- @steps, do: step!(ctx, step)
      assert [%{waits_for: :incus, problem: {:project, :foreign}}] = status(ctx)
      assert record(ctx, project).current_state == "opening"
      assert made(ctx)["macus"] == other
      # Its name is final.
      assert name(ctx, @macus) == {:ok, "macus"}
    end

    test "asks nothing of an agent that may not ask, and the owner sees it", ctx do
      run(ctx, fn -> {:ok, _} = Agents.remove(ctx.uid, "claude") end)
      for _ <- 1..3, do: one!(ctx, :agents)
      with_process(ctx, :agents, fn -> connect!(ctx, "claude", false) end)
      ProjectIncus.put!(ctx.incus, ["macus"], ProjectIncus.project())
      run(ctx, fn -> {:ok, _} = Opening.open(ctx.state, ctx.uid, @macus, "macus", @claude) end)
      one!(ctx, :open)
      assert run(ctx, &Requests.waiting/0) == []
      assert [%{problem: {:project, :foreign}}] = status(ctx)
    end
  end

  describe "an opening that ends" do
    # After so many steps.
    for {how, counts} <- [owner: 0..14, command: 0..14, agent: [0, 4, 9, 14]],
        count <- counts do
      test "goes back after #{count} steps, by the #{how}, and nothing is left", ctx do
        project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
        rounds = Enum.take(Stream.cycle(@steps), unquote(count))
        for step <- rounds, do: step!(ctx, step)
        assert record(ctx, project).current_state == "opening"

        case unquote(how) do
          :owner ->
            run(ctx, fn -> {:ok, _} = Opening.close(ctx.state, ctx.uid, {project.id, 1}) end)

          # What the owner's command does. It says for whom Macus waits before it takes the
          # project out of Incus.
          :command ->
            [_, covered, _, granted] = has(ctx, "macus")
            assert {:ok, %{cancelled: true, closing: closing}} = close(ctx, project)
            waits = for %{"project" => "macus", "waiting_for" => sides} <- closing, do: sides
            if covered, do: assert("incus" in hd(waits))
            if granted, do: assert("exos" in hd(waits))

          :agent ->
            # Not `safe!/1` any more: `claude` has nothing then.
            run(ctx, fn -> {:ok, _} = Agents.remove(ctx.uid, "claude") end)
        end

        assert record(ctx, project).current_state == "removed"

        for _ <- 1..6, step <- @steps do
          one!(ctx, step)
          [there, covered, baseline, granted] = has(ctx, "macus")
          # In the opposite order.
          if not there, do: assert({covered, granted} == {false, false})
          if not baseline, do: assert(not granted)
        end

        assert has(ctx, "macus") == [false, false, false, false]

        refute run(ctx, fn ->
                 Repo.exists?(
                   from m in Member,
                     where:
                       is_nil(m.ended_revision) and
                         m.agent_project_id == ^project.id
                 )
               end)

        assert entries(document(ctx), @codex) == ctx.before

        # It asks nothing of Incus any more.
        log = length(ProjectIncus.log(ctx.incus))
        with_process(ctx, :open, fn -> for(_ <- 1..3, do: Opening.kick(ctx.state)) end)
        assert length(ProjectIncus.log(ctx.incus)) <= log + 1
      end
    end

    for direct <- [true, false] do
      @tag direct: direct
      test "is taken away by the owner's command without another look, direct: #{direct}", ctx do
        run(ctx, fn -> {:ok, _} = Opening.open(ctx.state, ctx.uid, @macus, "macus", @claude) end)
        one!(ctx, :open)
        project = run(ctx, fn -> Repo.get_by!(Project, name: "macus") end)
        assert {project.current_state, project.step} == {"opening", "made"}

        # It looks once an hour, so only the command can wake it.
        quiet!(ctx)
        pid = start_supervised!({Opening, opening(ctx)})
        :sys.get_state(pid)
        assert is_map_key(made(ctx), "macus")
        assert {:ok, %{cancelled: true, closing: []}} = close(ctx, project)
        :sys.get_state(pid)
        refute is_map_key(made(ctx), "macus")
      end
    end

    test "leaves Incus last, also if the VM has the shorter list first", ctx do
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      until!(ctx, fn -> run(ctx, fn -> Members.confirmed?(project) end) end)
      assert has(ctx, "macus") == [true, true, true, true]
      run(ctx, fn -> {:ok, _} = Opening.close(ctx.state, ctx.uid, {project.id, 1}) end)
      for _ <- 1..3, step <- [:list, :open], do: one!(ctx, step)
      assert has(ctx, "macus") == [true, false, true, true]
      # The owner grants are narrower first, and until then the baseline stays.
      for _ <- 1..3, step <- [:baseline, :look, :open], do: one!(ctx, step)
      assert has(ctx, "macus") == [true, false, true, true]
      for step <- [:agents, :open], do: one!(ctx, step)
      assert has(ctx, "macus") == [true, false, true, false]
      for step <- [:baseline, :look, :baseline, :open], do: one!(ctx, step)
      assert has(ctx, "macus") == [false, false, false, false]
    end

    test "keeps what somebody put into it", ctx do
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      step!(ctx, :open)
      ProjectIncus.put!(ctx.incus, ["macus", "other"], ["instances/web"])
      whole = made(ctx)["macus"]
      run(ctx, fn -> {:ok, _} = Opening.close(ctx.state, ctx.uid, {project.id, 1}) end)
      for _ <- 1..3, step <- @steps, do: step!(ctx, step)
      assert made(ctx)["macus"] == whole
    end

    test "because the only token expired is asked for again by the agent", ctx do
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      for step <- [:open, :list, :open], do: step!(ctx, step)

      run(ctx, fn ->
        from(t in BearerToken, where: t.principal == @claude and t.current_state == "active")
        |> Repo.update_all(set: [expires_at: ~U[2026-01-01 00:00:00.000000Z]])
      end)

      one!(ctx, :open)
      assert record(ctx, project).current_state == "removed"
      assert run(ctx, fn -> Projects.cancelled(:no_access) end) |> length() == 1
      for _ <- 1..4, step <- @steps, do: one!(ctx, step)
      assert has(ctx, "macus") == [false, false, false, false]
    end

    test "stays if another agent is to have it", ctx do
      ctx = %{ctx | before: nil}
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      run(ctx, fn -> {:ok, _} = Opening.admit(ctx.state, ctx.uid, {project.id, 1}, @codex) end)
      step!(ctx, :open)

      run(ctx, fn -> {:ok, _} = Opening.dismiss(ctx.state, ctx.uid, {project.id, 2}, @claude) end)

      assert record(ctx, project).current_state == "opening"
      for _ <- 1..7, step <- @steps, do: step!(ctx, step)
      finished!(ctx, project, [@codex])
      assert writes(ctx, "claude") == ["agents", "builds"]
    end
  end

  describe "an open project" do
    setup ctx do
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      finish!(ctx, project, :nothing)
      %{project: record(ctx, project)}
    end

    test "is joined by another agent after the owner's yes, and left again", ctx do
      ctx = %{ctx | before: nil}
      mine = entries(document(ctx), @claude)
      [request] = ask!(ctx, "codex", "secret-owner/macus")
      assert request.kind == "join"
      assert name(ctx, @macus) == {:ok, "macus"}
      writes = ProjectIncus.writes(ctx.incus)
      for step <- @steps, do: step!(ctx, step)
      assert writes(ctx, "codex") == ["agents"]
      approve!(ctx, request, "macus")
      assert told(ctx, "codex", "secret-owner/macus") == :waiting
      step!(ctx, :agents)
      assert told(ctx, "codex", "secret-owner/macus") == {:active, "macus"}
      assert writes(ctx, "codex") == ["agents", "macus"]
      assert entries(document(ctx), @claude) == mine

      # Nothing is made for it.
      assert ProjectIncus.writes(ctx.incus) == writes
      seen = {ctx.project.id, record(ctx, ctx.project).revision}
      run(ctx, fn -> {:ok, _} = Opening.dismiss(ctx.state, ctx.uid, seen, @codex) end)
      step!(ctx, :agents)
      assert writes(ctx, "codex") == ["agents"]
      assert entries(document(ctx), @claude) == mine
      assert ended(ctx, @codex, "macus") == [ExOSPolicy.revision(ctx.policy)]
    end

    test "is closed for all, and stays in Incus with what is in it", ctx do
      ProjectIncus.put!(ctx.incus, ["macus", "other"], ["instances/web"])
      whole = made(ctx)
      close!(ctx, "macus")
      for _ <- 1..4, step <- @steps, do: step!(ctx, step)
      assert has(ctx, "macus") == [true, false, false, false]
      assert made(ctx) == whole
      assert status(ctx) == []
    end

    for {title, lost} <- [
          {"no answer and never arrived", :held},
          {"no answer and was taken", :lost}
        ] do
      test "ends with the revision that exOS confirmed, after a document with #{title}", ctx do
        seen = {ctx.project.id, ctx.project.revision}
        run(ctx, fn -> {:ok, _} = Opening.dismiss(ctx.state, ctx.uid, seen, @claude) end)
        before = ExOSPolicy.revision(ctx.policy)

        # The first document: neither its answer nor the look after it arrives.
        ExOSPolicy.set(ctx.policy, put: unquote(lost), silent: true)
        one!(ctx, :agents)
        ExOSPolicy.set(ctx.policy, get: :ok)
        sent = documents(ctx) |> Enum.map(& &1["revision"]) |> Enum.max()
        assert sent > before
        assert ended(ctx, @claude, "macus") == [nil]
        again? = fn -> again(ctx) end
        assert again?.() == {:error, :access_ending}

        # The project itself stays open, so the agent asks for it and the owner agrees.
        [request] = ask!(ctx, "claude", "secret-owner/macus", [])
        assert request == nil or request.kind == "join"

        ExOSPolicy.set(ctx.policy, put: :answered)
        for _ <- 1..2, do: step!(ctx, :agents)
        confirmed = ExOSPolicy.revision(ctx.policy)
        assert confirmed >= sent
        if unquote(lost) == :held, do: assert(confirmed > sent)
        assert ended(ctx, @claude, "macus") == [confirmed]

        # The held one is too old now, so it brings nothing back.
        ExOSPolicy.arrive(ctx.policy)
        refute allowed?(ctx, "claude", "macus")
        assert {:ok, _} = again?.()
        for _ <- 1..2, step <- @steps, do: step!(ctx, step)
        assert told(ctx, "claude", "secret-owner/macus") == {:active, "macus"}
        assert ended(ctx, @claude, "macus") == [confirmed, nil]
      end
    end

    test "that was closed is not opened again for its agent before exOS confirmed it", ctx do
      close!(ctx, "macus")
      for step <- [:open, :list, :baseline, :look], do: step!(ctx, step)
      open = fn -> Opening.open(ctx.state, ctx.uid, @macus, "macus", @claude) end
      assert run(ctx, open) == {:error, :access_ending}
      # Nothing of the refused one is left.
      assert record(ctx, ctx.project).current_state == "removed"
      step!(ctx, :agents)
      assert {:ok, again} = run(ctx, open)
      assert again.revision == ctx.project.revision + 2
      assert record(ctx, again).step == nil
      finish!(ctx, again, :server)
      finished!(ctx, again, [@claude])
      assert ended(ctx, @claude, "macus") |> length() == 2
    end
  end

  @tag :direct
  test "on the direct path everything but the owner grants is ready, and the switch does the rest",
       ctx do
    run(ctx, fn -> {:ok, _} = Opening.open(ctx.state, ctx.uid, @macus, "macus", @claude) end)
    for _ <- 1..6, step <- @steps, do: one!(ctx, step)
    assert has(ctx, "macus") == [true, true, true, false]
    assert document(ctx) == nil
    project = run(ctx, fn -> Repo.get_by!(Project, name: "macus") end)
    assert project.current_state == "active"
    refute run(ctx, fn -> Members.confirmed?(project) end)

    with_process(ctx, :agents, fn ->
      run(ctx, fn -> {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos") end)
      for name <- ["claude", "codex"], do: connect!(ctx, name, true)
    end)

    for _ <- 1..2, step <- @steps, do: one!(ctx, step)
    assert told(ctx, "claude", "secret-owner/macus") == {:active, "macus"}
    assert writes(ctx, "claude") == ["agents", "builds", "macus"]
    assert writes(ctx, "codex") == ["agents"]
  end

  test "all processes come to the end by themselves after the owner's yes", ctx do
    update = &BaselineAppliance.set!(ctx.vm, seed: Map.put(&1, "state", "installed"))
    update.(BaselineAppliance.get(ctx.vm, :seed))

    seed = [
      client: ctx.runtime,
      seed: {__MODULE__, :no_seed, []},
      baseline: {__MODULE__, :deliver_and_look, [ctx]},
      interval_ms: @hour,
      name: {:via, Registry, {Store.registry(), {SeedDelivery, gateway(ctx)}}}
    ]

    start_supervised!({SeedDelivery, seed})
    start_supervised!({OwnerGrantsDelivery, grants(ctx)})
    start_supervised!({Incus.Access.Delivery, list(ctx)})
    start_supervised!({Opening, Keyword.merge(opening(ctx), soon_ms: 50)})
    [request] = ask!(ctx, "claude", "secret-owner/macus")
    project = approve!(ctx, request, "macus")
    assert eventually(fn -> told(ctx, "claude", "secret-owner/macus") == {:active, "macus"} end)
    finished!(ctx, project, [@claude])

    # And back, by one change of the owner.
    [request] = ask!(ctx, "claude", "secret-owner/exos")
    other = approve!(ctx, request, "exos")
    assert eventually(fn -> record(ctx, other).step != nil end)

    case run(ctx, fn -> Opening.close(ctx.state, ctx.uid, {other.id, 1}) end) do
      {:ok, _} -> assert eventually(fn -> made(ctx) |> Map.keys() == ["default", "macus"] end)
    end

    # The same by the owner's command, which waits for those that confirm it.
    [request] = ask!(ctx, "claude", "secret-owner/third")
    third = approve!(ctx, request, "third")
    assert eventually(fn -> record(ctx, third).step != nil end)
    assert {:ok, %{project: "third", closing: []} = done} = close(ctx, third, 10_000)
    # It can have opened in the meantime, and then it stays in Incus.
    left = if done.cancelled, do: ["default", "macus"], else: ["default", "macus", "third"]
    assert eventually(fn -> made(ctx) |> Map.keys() == left end)
    assert "cancel" in steps(ctx, third) == done.cancelled
  end

  # What `Macus.Incus.Images` and an opening do at the same time. Here the other projects
  # of the agents are in Incus too.
  describe "with the commands for images" do
    setup ctx do
      for name <- ["agents", "builds"],
          do: ProjectIncus.put!(ctx.incus, [name], ProjectIncus.project())

      server = ImageServer.start!(Path.dirname(gateway(ctx)))
      client = {__MODULE__, :client, [ctx.owners]}
      opts = [state: ctx.state, uid: ctx.uid, client: client, catalog: server.opts]
      start_supervised!({Incus.Images, opts})
      # `codex` gets other versions too.
      ctx = Map.merge(ctx, %{server: server, before: nil})
      for step <- [:baseline, :agents], do: images_step!(ctx, step)
      ctx
    end

    test "an opening gets the images without the image server, and nothing is left", ctx do
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")

      until!(ctx, fn -> record(ctx, project).current_state == "active" end)
      assert named(ctx, "macus") == %{"debian/13" => @image}
      writes = ProjectIncus.writes(ctx.incus)

      for _ <- 1..2, step <- @steps, do: images_step!(ctx, step)
      assert ProjectIncus.writes(ctx.incus) == writes
      assert [%{waiting: nil, projects: []}] = shown(ctx)
      assert ImageServer.asked(ctx.server) == []
      assert ProjectIncus.asked(ctx.incus) == []
      finished!(ctx, project, [@claude])
    end

    # 0 to 14 steps after the owner agreed. By then the project is open.
    for order <- [:forward, :backward], number <- 0..14 do
      test "an update after #{number} steps of an opening, #{order}, names nothing early", ctx do
        steps = if unquote(order) == :forward, do: @steps, else: Enum.reverse(@steps)
        project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")

        {before, later} =
          steps |> List.duplicate(9) |> Enum.concat() |> Enum.split(unquote(number))

        for step <- before, do: images_step!(ctx, step)
        update!(ctx, %{"debian/13" => "c"}, {:update, nil})
        for step <- later, do: images_step!(ctx, step)

        finished!(ctx, project, [@claude])
        c = String.duplicate("c", 64)
        for name <- ["agents", "macus"], do: assert(named(ctx, name) == %{"debian/13" => c})
        assert c in images_of(document(ctx)["grants"], "macus")
        assert [%{waiting: nil}] = shown(ctx)
        # Only the command asked for it, and only for `default`.
        assert ProjectIncus.asked(ctx.incus) == [{"default", c}]
      end
    end

    test "a cancelled opening leaves the images in `default`", ctx do
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      until!(ctx, fn -> record(ctx, project).step == "covered" end)
      update!(ctx, %{"debian/13" => "c", "alpine/3.23" => "d"}, {:update, nil})
      update!(ctx, %{"debian/13" => "c", "alpine/3.23" => "d"}, {:add, "alpine/3.23"})
      # exOS uses the baseline with them, and the opening has added them.
      for step <- [:baseline, :look, :baseline, :open], do: images_step!(ctx, step)
      assert map_size(made(ctx)["macus"]["images"]) == 3
      assert map_size(named(ctx, "macus")) == 2
      kept = made(ctx)["default"]

      project = record(ctx, project)
      assert project.current_state == "opening"
      seen = {project.id, project.revision}
      run(ctx, fn -> {:ok, _} = Opening.close(ctx.state, ctx.uid, seen) end)
      for _ <- 1..5, step <- @steps, do: images_step!(ctx, step)
      refute is_map_key(made(ctx), "macus")
      assert made(ctx)["default"] == kept
      assert map_size(kept["images"]) == 3
      assert Enum.map(shown(ctx), & &1.waiting) == [nil, nil]
    end

    test "no image is called ready while an open project lacks it", ctx do
      project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
      until!(ctx, fn -> run(ctx, fn -> Members.confirmed?(project) end) end)
      images_step!(ctx, :baseline)
      assert [%{waiting: nil}] = shown(ctx)
      update!(ctx, %{"alpine/3.23" => "d"}, {:add, "alpine/3.23"})
      # It is open before exOS has the new baseline.
      step!(ctx, :open)
      assert record(ctx, project).current_state == "active"
      assert named(ctx, "macus") == %{"debian/13" => @image}

      assert [%{name: "alpine/3.23", waiting: :baseline}, %{waiting: :projects} = debian] =
               shown(ctx)

      assert debian.projects == ["macus"]

      # Incus does not take it for this project at first.
      setting = ["macus", "config", "restricted.images.servers"]
      ProjectIncus.put!(ctx.incus, setting, "example.com")
      for step <- [:baseline, :look, :baseline], do: images_step!(ctx, step)
      assert [%{waiting: :projects, projects: ["macus"]}, %{waiting: nil}] = shown(ctx)
      ProjectIncus.drop!(ctx.incus, setting)
      for step <- [:baseline, :agents], do: images_step!(ctx, step)
      assert [%{waiting: nil}, %{waiting: nil}] = shown(ctx)
      assert Map.keys(named(ctx, "macus")) == ["alpine/3.23", "debian/13"]
    end

    # The image server has these versions, and the owner confirms the plan.
    defp update!(ctx, versions, request) do
      products =
        for {name, letter} <- versions,
            do: ImageServer.product(name, %{"20270101_05:24" => letter})

      ImageServer.publish!(ctx.server, products)
      letters = Map.values(versions)
      ProjectIncus.offer!(ctx.incus, Enum.map(letters, &String.duplicate(&1, 64)))

      run(ctx, fn ->
        {:ok, %{id: id}} = Incus.Images.plan(ctx.state, request)
        {:ok, _entries} = Incus.Images.confirm(ctx.state, id, 0)
      end)

      names!(ctx)
    end

    # A step, and what `Macus.Incus.Images` does because of it.
    defp images_step!(ctx, step) do
      step!(ctx, step)
      compared!(ctx)
      names!(ctx)
    end

    defp compared!(ctx) do
      [{pid, _}] = Registry.lookup(Store.registry(), {Incus.Images, gateway(ctx)})
      :sys.get_state(pid)
    end

    # Whatever is done in which order, a name means only a version that exOS has in its
    # baseline, in each project that is open or about to be.
    defp names!(ctx) do
      listed = images_of(ExOSPolicy.bounds(ctx.policy)["grants"])

      for {_name, print} <- Enum.flat_map(made(ctx), fn {name, _} -> named(ctx, name) end),
          do: assert(print in listed)

      :ok
    end

    defp images_of(grants, project \\ nil) do
      for %{"images" => images} = grant <- grants,
          project == nil or project in grant["namespaces"],
          print <- images,
          uniq: true,
          do: print
    end

    defp named(ctx, project),
      do: Map.new(made(ctx)[project]["aliases"], fn {name, entry} -> {name, entry["target"]} end)

    defp shown(ctx) do
      run(ctx, fn ->
        {:ok, entries} = Incus.Images.show(ctx.state)
        entries
      end)
    end
  end

  def no_seed, do: :error

  def deliver_and_look(ctx, client, rounds \\ 5) do
    outcome = BaselineDelivery.bring_in_line(ctx.state, client)

    if outcome in [:delivered, :stored] and rounds > 0 do
      look(ctx)
      deliver_and_look(ctx, client, rounds - 1)
    else
      outcome
    end
  end

  test "a host that is not this Mac's gets nothing", ctx do
    project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
    # Nobody has compared the data disk yet.
    start_supervised!({Incus.Access.Delivery, [compares_host: true] ++ list(ctx)})
    pid = start_supervised!({Opening, opening(ctx)})
    :sys.get_state(pid)
    found = run(ctx, fn -> Opening.status(ctx.state) end)
    assert [%{waits_for: :incus, problem: {:project, :unavailable}}] = found
    assert run(ctx, fn -> Opening.name(ctx.state, @exos) end) == {:error, :unavailable}
    assert ProjectIncus.log(ctx.incus) == []
    assert record(ctx, project).step == nil
  end

  test "no address or name is logged or in a crash report", ctx do
    {_, log} =
      ExUnit.CaptureLog.with_log(fn ->
        project = ask_and_approve!(ctx, "claude", "secret-owner/macus", "macus")
        ProjectIncus.stop_at!(ctx.incus, 2, :refused)
        step!(ctx, :open)
        finish!(ctx, project, :nothing)
        ProjectIncus.put!(ctx.incus, ["exos"], ProjectIncus.project())
        ask_and_approve!(ctx, "claude", "secret-owner/exos", "exos")
        step!(ctx, :open)
        # A store that goes away in the middle.
        ask_and_approve!(ctx, "claude", "secret-owner/third", "third")
        quiet!(ctx)
        pid = start_supervised!({Opening, opening(ctx)})
        stop_store!(ctx)
        GenServer.cast(pid, :look)
        :sys.get_state(pid)
        StoreFixtures.start!(ctx.state, ctx.uid)
      end)

    assert log =~ "Macus cannot make an agent project in Incus yet (project: not_done)"
    assert log =~ "Macus stopped opening an agent project"
    refute log =~ "secret-owner"
  end

  # The owner and the agents.

  defp ask!(ctx, name, repository, _opts \\ nil) do
    run(ctx, fn -> {:ok, _} = Requests.ask(name, %{"repository" => repository}) end)

    for %{principal: principal} = r <- run(ctx, &Requests.waiting/0),
        principal == "agent:" <> name,
        do: r
  end

  defp approve!(ctx, request, name) do
    {:ok, project} =
      run(ctx, fn ->
        Opening.approve(ctx.state, ctx.uid, request.id, request.revision, name)
      end)

    project
  end

  defp ask_and_approve!(ctx, agent, repository, name),
    do: ctx |> ask!(agent, repository) |> List.last() |> then(&approve!(ctx, &1, name))

  defp again(ctx) do
    run(ctx, fn ->
      project = Repo.get_by!(Project, name: "macus")
      Opening.admit(ctx.state, ctx.uid, {project.id, project.revision}, @claude)
    end)
  end

  defp close!(ctx, name) do
    run(ctx, fn ->
      project = Repo.get_by!(Project, name: name, current_state: "active")
      {:ok, _} = Opening.close(ctx.state, ctx.uid, {project.id, project.revision})
    end)
  end

  defp close(ctx, %{id: id, revision: revision}, wait_ms \\ 0),
    do: run(ctx, fn -> Closing.close(ctx.state, ctx.uid, {id, revision}, wait_ms: wait_ms) end)

  defp connect!(ctx, name, changes) do
    run(ctx, fn ->
      {:ok, _token, client} = OwnerGrantsDelivery.add(ctx.state, ctx.uid, name, changes, [])
      {:ok, _, _} = Agents.complete(ctx.uid, name, client.bearer_token.token_id)
    end)
  end

  # What the agent is told that asks now.
  defp told(ctx, name, repository) do
    run(ctx, fn ->
      token =
        Repo.one!(
          from t in BearerToken,
            where: t.principal == ^("agent:" <> name) and t.current_state == "active"
        )

      {:ok, answer} = Requests.request(token.token_id, %{"repository" => repository})
      answer
    end)
  end

  defp name(ctx, address),
    do: with_process(ctx, :open, fn -> run(ctx, fn -> Opening.name(ctx.state, address) end) end)

  # After one more look.
  defp status(ctx),
    do: with_process(ctx, :open, fn -> run(ctx, fn -> Opening.status(ctx.state) end) end)

  # The steps.

  defp finish!(ctx, project, stop) do
    for _ <- 1..8, step <- @steps, do: step!(ctx, step, stop)
    settled!(ctx)
    assert record(ctx, project).current_state == "active"
  end

  defp until!(ctx, done?, rounds \\ 8) do
    unless done?.() do
      if rounds == 0, do: flunk("not reached")
      for step <- Enum.drop(@steps, 0), not done?.(), do: step!(ctx, step)
      until!(ctx, done?, rounds - 1)
    end
  end

  defp settled!(ctx) do
    refute run(ctx, &Grants.unsettled?/0)
    refute run(ctx, &ExOSBaselines.shorter?/0)
    assert run(ctx, &Projects.opening/0) == []
  end

  defp step!(ctx, step, stop \\ :nothing) do
    case stop do
      :nothing ->
        :ok

      :server ->
        restart!(ctx)

      # Nothing of exOS answers, whatever is tried, and then it is there again.
      :exos ->
        ExOSPolicy.set(ctx.policy, get: :lost, put: {:refused, 503, "policy_unavailable"})
        one!(ctx, step)
        safe!(ctx)
        ExOSPolicy.set(ctx.policy, get: :ok, put: :answered)

      # The VM is off, and comes back with another start and another root. exOS starts.
      # Nothing goes on before the new start of the VM has its list.
      :vm ->
        AccessProgram.change(ctx.program, runtime: "stopped")
        unavailable = %{status: 503, body: %{}}
        BaselineAppliance.set!(ctx.vm, get: unavailable, put: unavailable)
        ExOSPolicy.set(ctx.policy, get: :lost)
        if step != :look, do: one!(ctx, step)
        safe!(ctx)
        ExOSPolicy.set(ctx.policy, get: :ok)
        BaselineAppliance.set!(ctx.vm, get: :ok, put: :ok)
        AccessProgram.change(ctx.program, runtime: "ready")
        AccessProgram.restart(ctx.program)
        if step != :look, do: BaselineAppliance.new_root!(ctx.vm)
        BaselineAppliance.run!(ctx.vm, "vz")
        look(ctx)
        before = covered_steps(ctx)
        one!(ctx, :open)
        assert covered_steps(ctx) == before
        safe!(ctx)
        one!(ctx, :list)

        # The new root has no baseline, and exOS takes the owner grants only with it.
        if step == :agents do
          one!(ctx, :agents)
          safe!(ctx)
          for step <- [:baseline, :look, :baseline], do: one!(ctx, step)
        end
    end

    one!(ctx, step)
    safe!(ctx)
  end

  # Those that go on only with a certificate that covers the project.
  defp covered_steps(ctx) do
    names = ["cover", "activate"]

    run(ctx, fn ->
      Repo.aggregate(from(e in Event.of(Project), where: e.name in ^names), :count)
    end)
  end

  defp one!(ctx, :look), do: look(ctx)
  defp one!(ctx, :baseline), do: BaselineDelivery.bring_in_line(ctx.state, ctx.runtime)
  defp one!(ctx, process), do: with_process(ctx, process, fn -> :ok end)

  # One start of a process, with its look, and its stop.
  defp with_process(ctx, :open, fun) do
    quiet!(ctx)
    result = with_child({Opening, opening(ctx)}, fun)
    stop_supervised!(:registered)
    result
  end

  defp with_process(ctx, :list, fun), do: with_child({Incus.Access.Delivery, list(ctx)}, fun)
  defp with_process(ctx, :agents, fun), do: with_child({OwnerGrantsDelivery, grants(ctx)}, fun)

  defp with_child({module, _opts} = child, fun) do
    pid = start_supervised!(child)
    :sys.get_state(pid)
    result = fun.()
    :sys.get_state(pid)
    stop_supervised!(module)
    result
  end

  defp opening(ctx) do
    incus = {__MODULE__, :incus, [ctx.program, ctx.owners]}
    [state: ctx.state, incus: incus, interval_ms: @hour, soon_ms: @hour]
  end

  defp list(ctx),
    do: [
      state: ctx.state,
      client: ctx.runtime,
      seed: {__MODULE__, :signer, [ctx.key]},
      interval_ms: @hour
    ]

  defp grants(ctx),
    do: [
      state: ctx.state,
      uid: ctx.uid,
      client: {__MODULE__, :client, [ctx.client]},
      interval_ms: @hour
    ]

  # The process for the list is registered, and does nothing itself.
  defp quiet!(ctx) do
    key = {Incus.Access.Delivery, gateway(ctx)}
    test = self()
    value = %{client: ctx.runtime, seen: nil, compares_host: false, verification: nil}

    start_supervised!(%{
      id: :registered,
      start:
        {Task, :start_link,
         [
           fn ->
             {:ok, _} = Registry.register(Store.registry(), key, value)
             send(test, :registered)
             Process.sleep(:infinity)
           end
         ]}
    })

    assert_receive :registered
  end

  # exOS reads the file. A baseline that it takes is in force for the owner grants.
  defp look(ctx) do
    BaselineAppliance.look(ctx.vm)

    with file when file != nil <- BaselineAppliance.get(ctx.vm, :file),
         %{"document" => %{"state" => "active"}} <- BaselineAppliance.get(ctx.vm, :report),
         do: ExOSPolicy.set(ctx.policy, baseline: Jason.decode!(file))

    :ok
  end

  defp fault!(ctx, fault) do
    AccessProgram.change(ctx.program,
      answer: Map.get(%{list: :lost, program: :dropped}, fault, :given)
    )

    BaselineAppliance.set!(ctx.vm, put: if(fault == :baseline, do: :lost, else: :ok))
    puts = %{grants: :lost, held: :held}
    ExOSPolicy.set(ctx.policy, put: Map.get(puts, fault, :answered))
  end

  # What holds after every step, whatever was stopped.
  defp safe!(ctx) do
    assert ExOSPolicy.beyond(ctx.policy) == []

    # A create in another project waits all the time. exOS looks with this when the owner
    # approves it.
    assert allowed?(ctx, "claude", "agents")
    assert Enum.any?(document(ctx)["approvers"], &("agents" in &1["namespaces"]))

    for %{id: id, name: name} = project <- run(ctx, fn -> Repo.all(Project) end),
        project.address != nil do
      holders = run(ctx, fn -> Members.holders(project) end)

      # No other agent gets anything there, in any document that Macus ever sent.
      for document <- documents(ctx),
          %{"principals" => principals, "namespaces" => names} <- document["grants"],
          name in names,
          do: assert(principals -- run(ctx, fn -> ever(id) end) == [])

      # exOS takes no create for it before Macus has recorded that the certificate covers it,
      # and Macus sends none before the project is open.
      if Enum.any?(holders, &allowed?(ctx, String.replace_prefix(&1, "agent:", ""), name)) do
        assert "cover" in steps(ctx, project)

        for "agent:" <> _ = principal <- holders,
            project.current_state == "opening",
            do: assert(run(ctx, fn -> Members.waits?(principal, name) end))
      end
    end

    if ctx[:before],
      do:
        for(
          document <- Enum.drop(documents(ctx), ctx.sent),
          do: assert(entries(document, @codex) == ctx.before)
        )

    :ok
  end

  # Every agent that ever had the project.
  defp ever(id) do
    Repo.all(from m in Member, where: m.agent_project_id == ^id, select: m.principal)
  end

  defp finished!(ctx, %{id: id, name: name} = project, principals) do
    assert record(ctx, project).current_state == "active"
    assert has(ctx, name) == [true, true, true, true]
    assert made(ctx)[name]["config"][@mark] == "#{id}"

    for principal <- [@claude, @codex] do
      "agent:" <> agent = principal
      assert allowed?(ctx, agent, name) == principal in principals
    end

    assert run(ctx, &Requests.waiting/0) == []
    safe!(ctx)
  end

  # Incus, the certificate, the baseline in force and the owner grants.
  defp has(ctx, name) do
    named? = fn document ->
      entries =
        (document || %{"grants" => [], "approvers" => []}) |> Map.take(~w(grants approvers))

      Enum.any?(Enum.concat(Map.values(entries)), &(name in (&1["namespaces"] || [])))
    end

    [
      is_map_key(made(ctx), name),
      name in AccessProgram.covered(ctx.program),
      named?.(ExOSPolicy.bounds(ctx.policy)),
      named?.(document(ctx))
    ]
  end

  # The data disk: what Incus, the program and exOS keep there.
  defp disk(ctx) do
    policy = Agent.get(ctx.policy, &Map.take(&1, [:current, :used, :baseline]))
    vm = Agent.get(ctx.vm, &Map.take(&1, [:disk]))
    {made(ctx), policy, vm, AccessProgram.get(ctx.program, :seen)}
  end

  defp restore!(ctx, {incus, policy, vm, seen}) do
    Agent.update(ctx.incus, &%{&1 | projects: incus})
    AccessProgram.restart(ctx.program)
    AccessProgram.change(ctx.program, seen: seen)
    BaselineAppliance.set!(ctx.vm, vm)
    BaselineAppliance.run!(ctx.vm, "vz")
    ExOSPolicy.set(ctx.policy, policy)
    look(ctx)
  end

  defp made(ctx), do: ProjectIncus.projects(ctx.incus)
  defp document(ctx), do: ExOSPolicy.document(ctx.policy)

  # Every document that reached exOS, oldest first.
  defp documents(ctx) do
    for %{method: "PUT", body: body} <- ExOSRouter.verified(ctx.router), do: Jason.decode!(body)
  end

  # Byte for byte.
  defp entries(document, principal),
    do:
      for(grant <- document["grants"], principal in grant["principals"], do: Jason.encode!(grant))

  defp allowed?(ctx, agent, project) do
    claims = %{"principal" => "agent:" <> agent, "gateway" => "macus", "target" => "local"}
    ExOSPolicy.writes?(ctx.policy, claims, @create, project)
  end

  defp writes(ctx, agent),
    do:
      for({@create, project} <- ExOSPolicy.allowed(ctx.policy, "agent:" <> agent), do: project)
      |> Enum.sort()

  defp record(ctx, project), do: run(ctx, fn -> Repo.get!(Project, project.id) end)

  defp steps(ctx, project),
    do: run(ctx, fn -> Repo.all(from e in Event.of(project), order_by: e.id, select: e.name) end)

  defp asked(ctx),
    do:
      run(ctx, fn ->
        Repo.all(from r in Request, order_by: r.id, select: {r.principal, r.current_state})
      end)

  defp ended(ctx, principal, name) do
    run(ctx, fn ->
      Repo.all(
        from m in Member,
          join: p in assoc(m, :agent_project),
          where: m.principal == ^principal and p.name == ^name,
          order_by: m.id,
          select: m.ended_revision
      )
    end)
  end

  defp stop_store!(ctx) do
    {:ok, store} = Store.prepare(ctx.state, ctx.uid, account: "owner")

    for spec <- Store.child_specs(store),
        do: stop_supervised(Supervisor.child_spec(spec, []).id)

    assert Store.repo(ctx.state) == nil
  end

  defp restart!(ctx) do
    stop_store!(ctx)
    StoreFixtures.start!(ctx.state, ctx.uid)
  end

  defp gateway(ctx), do: Configuration.gateway_dir(ctx.state)

  defp eventually(fun, tries \\ 600) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(25) && eventually(fun, tries - 1)
    end
  end

  defp image!(name), do: created!(%Image{name: name}, "add")

  defp version!(image, fingerprint) do
    version =
      created!(
        %ImageVersion{
          agent_image_id: image.id,
          fingerprint: fingerprint,
          released_at: ~U[2026-12-29 05:24:00.000000Z]
        },
        "copy"
      )

    {:ok, version} = Governed.transition(version, Actor.system(), "take")
    {:ok, version} = Governed.transition(version, Actor.system(), "list")
    version
  end

  defp created!(record, event) do
    record = Repo.insert!(record)
    {:ok, _} = Governed.created(record, Actor.system(), event)
    record
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
