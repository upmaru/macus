defmodule Macus.ExOS.BaselineDeliveryTest do
  @moduledoc """
  The baseline on its way to an appliance and back in exOS's report, with one
  test for each row of design decision 4 of `deliver-exos-baseline`. The
  appliance is a fixture (`Macus.TestSupport.BaselineAppliance`). Its reports are
  those of upmaru/exos.
  """

  # Not async: the log is captured.
  use ExUnit.Case, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  @moduletag :capture_log

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Access.{Agents, Projects, Source}
  alias Macus.ExOS.{BaselineDelivery, Identity, SeedDelivery}
  alias Macus.Runtime.Client

  alias Macus.Store.{Actor, Event, ExOSBaseline, ExOSIdentity, WorkloadRoutes}

  alias Macus.TestSupport.{BaselineAppliance, DexFixtures, StoreFixtures}

  @host "macus-" <> String.duplicate("1", 32)
  @other "macus-" <> String.duplicate("2", 32)
  @overtaken ["policy_older", "policy_revision_conflict"]

  setup do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    ctx = new_state!(root, "a")
    run(ctx, fn -> ExOSIdentity.adopt_host!(@host) end)
    vm = BaselineAppliance.start!(ctx.state)
    BaselineAppliance.run!(vm, @host)
    {:ok, client} = Client.new(ctx.state, ctx.uid)
    Map.merge(ctx, %{root: root, vm: vm, client: client})
  end

  defp new_state!(root, name) do
    dir = Path.join(root, name)
    File.mkdir_p!(Path.join(dir, "server"))
    for path <- [dir, Path.join(dir, "server")], do: File.chmod!(path, 0o700)
    {:ok, state} = Configuration.new(dir)
    uid = File.lstat!(dir).uid
    %{state: state, uid: uid, store: StoreFixtures.start!(state, uid)}
  end

  describe "the baseline" do
    test "is recorded, sent once and in force only when exOS says so", ctx do
      assert deliver(ctx) == :delivered
      assert [bytes] = baselines(ctx)
      assert %{"kind" => "baseline", "target" => @host} = document = Jason.decode!(bytes)
      assert document["capacity"] |> hd() |> Map.fetch!("memory_bytes") == 3 * 1024 ** 3
      assert document["capacity"] |> hd() |> Map.fetch!("disk_bytes") == 24 * 1024 ** 3
      # No project was named, so agents get nothing.
      for grant <- document["grants"], do: assert(grant["namespaces"] == [])
      assert records(ctx) == [{document["revision"], "sent"}]

      # exOS has not read it yet.
      assert deliver(ctx) == :stored
      assert records(ctx) == [{document["revision"], "stored"}]

      look(ctx)
      assert deliver(ctx) == :active
      events = events(ctx)
      for _ <- 1..3, do: assert(deliver(ctx) == :active)
      assert events(ctx) == events
      assert Enum.map(events, &elem(&1, 1)) == ["send", "store", "activate"]
      assert baselines(ctx) == [bytes]
    end

    test "is sent again with a higher revision when its content changes", ctx do
      first = active!(ctx)
      :ok = StoreFixtures.projects!(ctx.state, ctx.uid)
      assert deliver(ctx) == :delivered
      second = List.last(baselines(ctx))
      assert revision(second) > revision(first)
      # What exOS says is still about the first one.
      assert deliver(ctx) == :stored
      look(ctx)
      assert deliver(ctx) == :active
      assert records(ctx) == [{revision(first), "superseded"}, {revision(second), "active"}]
    end

    test "follows the size of the VM", ctx do
      first = active!(ctx)
      larger = %{"cpu_count" => 8, "memory_mib" => 8192, "data_disk_gib" => 64}
      set!(ctx, config: larger)
      assert deliver(ctx) == :delivered
      assert [^first, second] = baselines(ctx)
      assert [_, %{"limits" => limits}] = Jason.decode!(second)["grants"]

      assert limits == %{
               "cpu" => 8,
               "memory_bytes" => 7 * 1024 ** 3,
               "disk_bytes" => 48 * 1024 ** 3
             }
    end
  end

  describe "design decision 4:" do
    test "the store is lost", ctx do
      :ok = StoreFixtures.projects!(ctx.state, ctx.uid)
      active!(ctx)
      # exOS has also used a revision that is far ahead of the clock.
      ahead = System.os_time(:second) + 1_000_000
      update!(ctx, :disk, &%{active: ahead, used: Map.put(&1.used, ahead, "sha256:ahead")})
      look(ctx)

      new = %{new_state!(ctx.root, "b") | store: nil} |> Map.merge(%{vm: ctx.vm})
      run(new, fn -> ExOSIdentity.adopt_host!(@host) end)
      new = Map.put(new, :client, ctx.client)

      assert deliver(new) == :delivered
      document = ctx |> baselines() |> List.last() |> Jason.decode!()
      assert document["revision"] == ahead + 1
      # The projects have to be named again.
      for grant <- document["grants"], do: assert(grant["namespaces"] == [])
      look(ctx)
      assert deliver(new) == :active
      assert length(baselines(ctx)) == 2
    end

    test "the data disk of the VM is restored", ctx do
      old_disk = BaselineAppliance.get(ctx.vm, :disk)
      :ok = StoreFixtures.projects!(ctx.state, ctx.uid, ["agents", "builds"])
      active!(ctx)
      older = BaselineAppliance.get(ctx.vm, :disk)
      :ok = StoreFixtures.projects!(ctx.state, ctx.uid)
      bytes = active!(ctx)
      before = events(ctx)

      # exOS takes the present file at its start, whatever its disk had.
      for disk <- [old_disk, older] do
        set!(ctx, disk: disk, report: nil)
        assert deliver(ctx) == :stored
        look(ctx)
        assert deliver(ctx) == :active
      end

      assert List.last(baselines(ctx)) == bytes
      assert length(baselines(ctx)) == 2
      assert events(ctx) == before
    end

    for reason <- @overtaken do
      test "an old store is restored, and exOS reports #{reason}", ctx do
        reason = unquote(reason)
        assert deliver(ctx) == :delivered
        [first] = baselines(ctx)
        used = revision(first) + if reason == "policy_older", do: 500, else: 0
        set!(ctx, disk: %{active: used, used: %{used => "sha256:other"}})
        look(ctx)
        report = BaselineAppliance.get(ctx.vm, :report)
        assert %{"reason" => ^reason, "state" => "refused"} = report["document"]
        assert report["highest_revision"] == used

        assert deliver(ctx) == :delivered
        assert [^first, second] = baselines(ctx)
        assert revision(second) > used
        assert content(second) == content(first)

        assert [{_, "send", nil}, {_, "store", nil}, {_, "refuse", ^reason}, {_, "send", nil}] =
                 events(ctx)

        look(ctx)
        assert deliver(ctx) == :active
        assert length(baselines(ctx)) == 2
      end

      test "a baseline that was in force meets #{reason}", ctx do
        first = active!(ctx)
        used = revision(first) + if unquote(reason) == "policy_older", do: 500, else: 0
        set!(ctx, disk: %{active: used, used: %{used => "sha256:other"}})
        look(ctx)
        assert deliver(ctx) == :delivered
        assert [^first, second] = baselines(ctx)
        assert revision(second) > used
        look(ctx)
        assert deliver(ctx) == :active
        assert records(ctx) == [{revision(first), "superseded"}, {revision(second), "active"}]
      end
    end

    test "a restored store with a lower revision goes above the reported one at once", ctx do
      ahead = System.os_time(:second) + 1_000_000
      set!(ctx, disk: %{active: ahead, used: %{ahead => "sha256:ahead"}})
      look(ctx)
      assert deliver(ctx) == :delivered
      assert [bytes] = baselines(ctx)
      assert revision(bytes) == ahead + 1
    end

    test "the VM has a new root", ctx do
      bytes = active!(ctx)
      before = events(ctx)
      BaselineAppliance.new_root!(ctx.vm)
      assert deliver(ctx) == :delivered
      assert baselines(ctx) == [bytes, bytes]
      assert deliver(ctx) == :stored
      BaselineAppliance.run!(ctx.vm, @host)
      look(ctx)
      assert deliver(ctx) == :active
      assert events(ctx) == before
    end

    test "the host ID changes", ctx do
      active!(ctx)
      new = %{new_state!(ctx.root, "b") | store: nil} |> Map.merge(%{vm: ctx.vm})
      run(new, fn -> ExOSIdentity.adopt_host!(@other) end)
      new = Map.put(new, :client, ctx.client)

      assert deliver(new) == :delivered
      bytes = List.last(baselines(ctx))
      assert Jason.decode!(bytes)["target"] == @other

      # exOS still has the earlier seed. What it says is not about this host.
      look(ctx)
      report = BaselineAppliance.get(ctx.vm, :report)
      assert report["document"]["reason"] == "policy_wrong_target"
      assert deliver(new) == :stored
      set!(ctx, report: BaselineAppliance.fixture("refused-host-unknown", %{}))
      assert deliver(new) == :stored
      assert length(baselines(ctx)) == 2

      set!(ctx, disk: %{active: nil, used: %{}})
      BaselineAppliance.run!(ctx.vm, @other)
      look(ctx)
      assert deliver(new) == :active
      assert length(baselines(ctx)) == 2
    end

    test "an answer is lost after the baseline was stored", ctx do
      set!(ctx, put: :lost)
      assert deliver(ctx) == :failed
      assert [{_, "sent"}] = records(ctx)
      # The state is read first, so it is not sent again.
      assert deliver(ctx) == :stored
      assert length(baselines(ctx)) == 1
    end

    test "an answer is lost before the baseline was stored", ctx do
      set!(ctx, put: %{raw: ""})
      assert deliver(ctx) == :failed
      # Without a state nothing is sent.
      set!(ctx, get: %{raw: ""}, put: :ok)
      assert deliver(ctx) == :not_ready
      assert length(baselines(ctx)) == 1
      set!(ctx, get: :ok)
      assert deliver(ctx) == :delivered
      assert [bytes, bytes] = baselines(ctx)
      assert length(records(ctx)) == 1
    end
  end

  describe "a stop of the server" do
    test "before the baseline was sent, and before its answer, keeps the revision", ctx do
      set!(ctx, put: %{raw: ""})
      assert deliver(ctx) == :failed
      restart!(ctx)
      set!(ctx, put: :lost)
      assert deliver(ctx) == :failed
      restart!(ctx)
      set!(ctx, put: :ok)
      assert deliver(ctx) == :stored
      assert [bytes, bytes] = baselines(ctx)
      assert length(records(ctx)) == 1
      restart!(ctx)
      look(ctx)
      assert deliver(ctx) == :active
    end

    test "between a refusal and the next baseline records neither", ctx do
      :delivered = deliver(ctx)
      [first] = baselines(ctx)
      used = revision(first) + 500
      set!(ctx, disk: %{active: used, used: %{used => "sha256:other"}})
      look(ctx)
      :ok = trigger!(ctx, "exos_baselines")
      assert_raise Exqlite.Error, fn -> deliver(ctx) end
      assert [{_, "sent"}] = records(ctx)
      assert length(baselines(ctx)) == 1

      run(ctx, fn -> Repo.query!("DROP TRIGGER stop") end)
      restart!(ctx)
      assert deliver(ctx) == :delivered
      assert [{_, "refused"}, {_, "sent"}] = records(ctx)
    end
  end

  describe "an appliance without the directory" do
    test "gets nothing, and nothing is recorded", ctx do
      unsupported = %{state: "unsupported", sha256: nil, report: nil}
      set!(ctx, supported: false)

      # Also a daemon from before the route.
      for answer <- [:ok, %{status: 200, body: unsupported}, %{status: 404, body: %{}}] do
        set!(ctx, get: answer)
        assert deliver(ctx) == :unsupported
      end

      assert {baselines(ctx), records(ctx)} == {[], []}
    end

    test "that says so only to the baseline has not stored it", ctx do
      set!(ctx, put: %{status: 200, body: %{state: "unsupported", sha256: nil, report: nil}})
      assert deliver(ctx) == :unsupported
      assert [{_, "sent"}] = records(ctx)
    end
  end

  test "an answer that is not about these bytes does not count as stored", ctx do
    zeros = String.duplicate("0", 64)

    for answer <- [
          %{status: 200, body: %{state: "installed", sha256: zeros, report: nil}},
          %{status: 200, body: %{state: "missing", sha256: nil, report: nil}},
          %{status: 200, body: %{state: "stored", sha256: zeros, report: nil}},
          %{status: 200, body: []},
          %{status: 400, body: %{error: %{code: "invalid_request"}}},
          %{status: 503, body: %{error: %{code: "unavailable"}}}
        ] do
      set!(ctx, put: answer)
      assert deliver(ctx) == :failed, inspect(answer)
      assert [{_, "sent"}] = records(ctx)
    end
  end

  test "without a clear state or the size of the VM nothing is recorded or sent", ctx do
    zeros = String.duplicate("0", 64)

    for answer <- [
          %{status: 503, body: %{error: %{code: "unavailable"}}},
          %{status: 200, body: %{state: "installed", sha256: nil, report: nil}},
          %{status: 200, body: %{state: "installed", sha256: "x", report: nil}},
          %{status: 200, body: %{state: "missing", sha256: zeros, report: nil}},
          %{status: 200, body: %{sha256: nil}},
          %{status: 200, body: "missing"}
        ] do
      set!(ctx, get: answer)
      assert deliver(ctx) == :not_ready, inspect(answer)
    end

    set!(ctx, get: :ok)

    for config <- [
          %{"cpu_count" => 4, "memory_mib" => 4096},
          %{"cpu_count" => 4, "memory_mib" => "4096", "data_disk_gib" => 32}
        ] do
      set!(ctx, config: config)
      assert deliver(ctx) == :not_ready
    end

    assert {baselines(ctx), records(ctx)} == {[], []}
  end

  describe "a report" do
    test "that is not about these bytes and this host changes nothing", ctx do
      :delivered = deliver(ctx)
      [bytes] = baselines(ctx)
      sha256 = BaselineAppliance.sha256(bytes)
      ours = %{["target"] => @host, ["document", "sha256"] => sha256}
      digest = "sha256:" <> sha256
      in_force = Map.put(ours, ["active", "digest"], digest)

      reports = [
        nil,
        [],
        "active",
        %{},
        BaselineAppliance.fixture("active", %{["target"] => @host}),
        BaselineAppliance.fixture("active", ours),
        BaselineAppliance.fixture("active", Map.delete(in_force, ["target"])),
        BaselineAppliance.fixture("active", Map.put(in_force, ["mode"], "standalone")),
        BaselineAppliance.fixture(
          "active",
          Map.put(in_force, ["format"], "exos-policy-report/2")
        ),
        BaselineAppliance.fixture("active", Map.put(in_force, ["highest_revision"], "9")),
        BaselineAppliance.fixture("active", Map.put(in_force, ["highest_revision"], -1)),
        BaselineAppliance.fixture("active", Map.put(in_force, ["document", "state"], "new")),
        BaselineAppliance.fixture("missing", %{["target"] => @host}),
        BaselineAppliance.fixture("refused-unreadable", %{["target"] => @host}),
        BaselineAppliance.fixture("refused", %{["target"] => @host}),
        BaselineAppliance.fixture("refused", Map.delete(ours, ["target"])),
        BaselineAppliance.fixture(
          "refused",
          Map.put(ours, ["document", "reason"], "policy_unavailable")
        )
      ]

      # A highest revision above ours would be a reason for a new one.
      reports =
        for report <- reports do
          if match?(%{"highest_revision" => n} when is_integer(n) and n > 0, report),
            do: %{report | "highest_revision" => 7},
            else: report
        end

      for report <- reports do
        set!(ctx, report: report)
        assert deliver(ctx) == :stored, inspect(report)
      end

      assert [{_, "stored"}] = records(ctx)
      set!(ctx, report: BaselineAppliance.fixture("active", in_force))
      assert deliver(ctx) == :active
      assert length(baselines(ctx)) == 1
    end

    test "with another refusal is no reason to try again until something changes", ctx do
      for {reason, known} <- [
            {"policy_malformed", "policy_malformed"},
            {"policy_wrong_issuer", "policy_wrong_issuer"},
            {"SECRET", "unknown"},
            {%{"SECRET" => 1}, "unknown"}
          ] do
        assert deliver(ctx) == :delivered
        bytes = List.last(baselines(ctx))
        sent = length(baselines(ctx))
        refuse!(ctx, bytes, reason, 0)

        for _ <- 1..3, do: assert(deliver(ctx) == {:refused, known})
        assert length(baselines(ctx)) == sent
        assert {revision(bytes), "refused"} == List.last(records(ctx))
        assert {_, "refuse", ^known} = List.last(events(ctx))
        # A new root may have an exOS that takes it.
        BaselineAppliance.new_root!(ctx.vm)
      end

      :delivered = deliver(ctx)
      refuse!(ctx, List.last(baselines(ctx)), "policy_malformed", 0)
      assert {:refused, _} = deliver(ctx)
      :ok = StoreFixtures.projects!(ctx.state, ctx.uid)
      assert deliver(ctx) == :delivered
    end

    test "about a file that is gone does not count", ctx do
      first = active!(ctx)
      set!(ctx, file: nil)
      assert deliver(ctx) == :delivered
      assert baselines(ctx) == [first, first]

      refuse!(ctx, first, "policy_malformed", 0)
      assert deliver(ctx) == :delivered
      second = List.last(baselines(ctx))
      refuse!(ctx, second, "policy_malformed", 0)
      assert deliver(ctx) == {:refused, "policy_malformed"}
      set!(ctx, file: nil)
      assert deliver(ctx) == :delivered
    end

    test "whose highest revision is below the refused one does not raise it for ever", ctx do
      for reason <- @overtaken, lower <- [1, nil] do
        :delivered = deliver(ctx)
        bytes = List.last(baselines(ctx))
        sent = length(baselines(ctx))
        refuse!(ctx, bytes, reason, lower && revision(bytes) - lower)
        for _ <- 1..3, do: assert(deliver(ctx) == {:refused, reason})
        assert length(baselines(ctx)) == sent
        BaselineAppliance.new_root!(ctx.vm)
      end
    end

    test "that goes, or says nothing about these bytes, leaves a refusal as it is", ctx do
      # `true`: it was in force before, so it gets one more try first.
      for once_active? <- [false, true] do
        if once_active?, do: refuse!(ctx, active!(ctx), "policy_malformed", 0)
        assert deliver(ctx) == :delivered
        bytes = List.last(baselines(ctx))
        # The report can go before exOS has said anything.
        set!(ctx, report: nil)
        assert deliver(ctx) == :stored
        refuse!(ctx, bytes, "policy_malformed", 0)
        assert deliver(ctx) == {:refused, "policy_malformed"}
        before = {baselines(ctx), events(ctx)}

        for report <- silent(bytes), restart? <- [false, true] do
          set!(ctx, report: report)
          if restart?, do: restart!(ctx)
          assert deliver(ctx) == {:refused, "policy_malformed"}, inspect(report)
          # exOS runs again and says the same.
          refuse!(ctx, bytes, "policy_malformed", 0)
          assert deliver(ctx) == {:refused, "policy_malformed"}
        end

        assert {baselines(ctx), events(ctx)} == before

        # Other content does not wait for exOS.
        set!(ctx, report: nil)
        :ok = StoreFixtures.projects!(ctx.state, ctx.uid, ["agents-#{once_active?}"])
      end

      assert deliver(ctx) == :delivered
    end

    test "that says active after a refusal gives one new revision, and then no other", ctx do
      assert deliver(ctx) == :delivered
      [first] = baselines(ctx)
      refuse!(ctx, first, "policy_malformed", 0)
      assert {:refused, _} = deliver(ctx)
      set!(ctx, report: nil)
      assert {:refused, _} = deliver(ctx)

      look(ctx)
      assert deliver(ctx) == :delivered
      assert deliver(ctx) == :stored
      look(ctx)

      for _ <- 1..3 do
        assert deliver(ctx) == :active
        set!(ctx, report: nil)
        assert deliver(ctx) == :stored
        look(ctx)
      end

      assert [^first, second] = baselines(ctx)
      assert content(second) == content(first)
      assert records(ctx) == [{revision(first), "refused"}, {revision(second), "active"}]
    end

    for reason <- @overtaken do
      test "that was missing before #{reason} still leads to a higher revision", ctx do
        assert deliver(ctx) == :delivered
        [first] = baselines(ctx)
        # Refused without a revision that would help, and then no report.
        refuse!(ctx, first, unquote(reason), nil)
        assert deliver(ctx) == {:refused, unquote(reason)}

        for report <- silent(first) do
          set!(ctx, report: report)
          assert deliver(ctx) == {:refused, unquote(reason)}
        end

        highest = revision(first) + 500
        refuse!(ctx, first, unquote(reason), highest)
        assert deliver(ctx) == :delivered
        assert [^first, second] = baselines(ctx)
        assert revision(second) > highest
        set!(ctx, report: nil)
        assert deliver(ctx) == :stored
        assert length(records(ctx)) == 2
      end
    end

    test "that refuses what was in force gives it one more try", ctx do
      first = active!(ctx)
      refuse!(ctx, first, "policy_malformed", 0)
      assert deliver(ctx) == :delivered
      assert [^first, second] = baselines(ctx)
      refuse!(ctx, second, "policy_malformed", 0)
      for _ <- 1..3, do: assert(deliver(ctx) == {:refused, "policy_malformed"})
      assert length(baselines(ctx)) == 2
    end
  end

  describe "a changed baseline while agents use exOS" do
    test "goes at once if it allows more, and waits for the owner grants if less", ctx do
      :ok = StoreFixtures.projects!(ctx.state, ctx.uid, ["agents", "builds"])
      bytes = active!(ctx)
      {:ok, 1} = run(ctx, fn -> WorkloadRoutes.change(ctx.uid, "exos") end)
      BaselineAppliance.new_root!(ctx.vm)
      assert deliver(ctx) == :delivered
      assert baselines(ctx) == [bytes, bytes]
      BaselineAppliance.run!(ctx.vm, @host)
      look(ctx)
      assert deliver(ctx) == :active

      # Less. Nobody has read the owner grants yet.
      {:ok, _} = run(ctx, fn -> Projects.set(ctx.uid, ["agents"]) end)
      before = events(ctx)
      for _ <- 1..2, do: assert(deliver(ctx) == :active)
      BaselineAppliance.new_root!(ctx.vm)
      assert deliver(ctx) == :delivered
      assert {baselines(ctx), events(ctx)} == {[bytes, bytes, bytes], before}

      # More, together with what is still closing.
      later = %Source{kind: :repository, address: "example.com/fixture/later"}

      run(ctx, fn ->
        {:ok, _, _} = Agents.add(ctx.uid, "claude", false, [])
        {:ok, project} = Projects.open(ctx.uid, later, "later", "agent:claude")
        {:ok, _} = StoreFixtures.opened(project.id)
      end)

      BaselineAppliance.run!(ctx.vm, @host)
      assert projects(active!(ctx)) == ["agents", "builds", "later"]
    end

    test "on the direct route too, once Macus has sent owner grants", ctx do
      :ok = StoreFixtures.projects!(ctx.state, ctx.uid, ["agents", "builds"])
      active!(ctx)

      {:ok, change} =
        run(ctx, fn -> Repo.transaction(fn -> Store.OwnerGrants.create!(7, "sha256:x") end) end)

      :ok = StoreFixtures.projects!(ctx.state, ctx.uid)
      assert deliver(ctx) == :active

      # Known, but the document of Macus can still arrive.
      seen = fn names ->
        {:ok, _} =
          run(ctx, fn -> Repo.transaction(fn -> Store.OwnerGrants.seen!(0, nil, names) end) end)
      end

      seen.(%{})
      assert deliver(ctx) == :active

      {:ok, _} =
        run(ctx, fn ->
          Repo.transaction(fn -> Store.OwnerGrants.answer!(change, "refuse", "x") end)
        end)

      assert projects(active!(ctx)) == ["agents"]
    end

    test "with the same content still gets a higher revision", ctx do
      :ok = StoreFixtures.projects!(ctx.state, ctx.uid)
      first = active!(ctx)
      {:ok, 1} = run(ctx, fn -> WorkloadRoutes.change(ctx.uid, "exos") end)
      used = revision(first) + 500
      set!(ctx, disk: %{active: used, used: %{used => "sha256:other"}})
      look(ctx)
      assert deliver(ctx) == :delivered
      assert content(List.last(baselines(ctx))) == content(first)
      assert ctx |> baselines() |> List.last() |> revision() > used
    end
  end

  describe "with the seed" do
    setup ctx do
      BaselineAppliance.set!(ctx.vm, exos: nil)
      :ok
    end

    test "a new root gets the baseline first, and exOS finds it at its start", ctx do
      pid = start!(ctx)
      assert [{:baseline, baseline}, {:seed, seed}] = BaselineAppliance.sent(ctx.vm)
      assert Jason.decode!(baseline)["target"] == @host
      assert Jason.decode!(seed)["host_id"] == @host
      assert [{_, "active"}] = records(ctx)
      assert SeedDelivery.host(ctx.state) == :ok

      BaselineAppliance.new_root!(ctx.vm)
      check(ctx, pid)

      assert [_, _, {:baseline, ^baseline}, {:seed, ^seed}] = BaselineAppliance.sent(ctx.vm)
      assert BaselineAppliance.get(ctx.vm, :report)["document"]["state"] == "active"
      check(ctx, pid)
      assert length(BaselineAppliance.sent(ctx.vm)) == 4
    end

    test "the seed waits while it is not known whether the baseline is there", ctx do
      set!(ctx, put: %{raw: ""})

      log =
        capture_log(fn ->
          pid = start!(ctx)
          assert [{:baseline, bytes}] = BaselineAppliance.sent(ctx.vm)
          assert capture_log(fn -> check(ctx, pid) end) == ""
          set!(ctx, get: %{raw: ""}, put: :ok)
          check(ctx, pid)
          assert [_, _] = BaselineAppliance.sent(ctx.vm)

          # A stop, and the baseline had arrived.
          stop_supervised!(SeedDelivery)
          restart!(ctx)
          set!(ctx, get: :ok, file: bytes)
          start!(ctx)
        end)

      assert [{:baseline, bytes}, {:baseline, bytes}, {:seed, _}] = BaselineAppliance.sent(ctx.vm)
      assert log =~ "Baseline for exOS not delivered: no success reported"
      assert log =~ "exOS seed not delivered: the baseline has to be there before it"
      assert SeedDelivery.host(ctx.state) == :ok
    end

    test "a store that cannot record the baseline keeps both here", ctx do
      :ok = trigger!(ctx, "exos_baselines")
      pid = start!(ctx)
      assert BaselineAppliance.sent(ctx.vm) == []
      run(ctx, fn -> Repo.query!("DROP TRIGGER stop") end)
      check(ctx, pid)
      assert [{:baseline, _}, {:seed, _}] = BaselineAppliance.sent(ctx.vm)
    end

    test "an appliance that takes no baseline gets its seed as before", ctx do
      set!(ctx, supported: false)
      start!(ctx)
      assert [{:seed, _}] = BaselineAppliance.sent(ctx.vm)
      assert records(ctx) == []
    end

    test "a baseline that is refused does not stop the seed", ctx do
      set!(ctx, exos: @host)
      bytes = active!(ctx)
      refuse!(ctx, bytes, "policy_malformed", 0)
      :delivered = deliver(ctx)
      refuse!(ctx, List.last(baselines(ctx)), "policy_malformed", 0)
      start!(ctx)
      # This exOS takes it at its start after all. A refused record cannot say so,
      # so the same content gets a new one.
      assert [_, _, {:seed, _}, {:baseline, _}] = BaselineAppliance.sent(ctx.vm)
    end

    test "the seed follows a refused baseline without a report, and nothing is logged again",
         ctx do
      set!(ctx, exos: @host)
      assert deliver(ctx) == :delivered
      [bytes] = baselines(ctx)
      refuse!(ctx, bytes, "policy_malformed", 0)
      assert {:refused, _} = deliver(ctx)

      # exOS stopped for it and gets a seed.
      set!(ctx, report: nil)
      log = capture_log(fn -> send(self(), {:started, start!(ctx)}) end)
      assert_received {:started, pid}
      assert log =~ "exOS refused the baseline (policy_malformed)"
      assert [{:baseline, ^bytes}, {:seed, _}, {:baseline, _}] = BaselineAppliance.sent(ctx.vm)

      last = List.last(baselines(ctx))
      refuse!(ctx, last, "policy_malformed", 0)
      check(ctx, pid)

      again =
        capture_log(fn ->
          for report <- silent(last) do
            set!(ctx, report: report)
            check(ctx, pid)
            refuse!(ctx, last, "policy_malformed", 0)
            check(ctx, pid)
          end
        end)

      refute again =~ "refused"
      assert length(BaselineAppliance.sent(ctx.vm)) == 3
    end

    test "the data disk of another Macus gets neither, and is not asked", ctx do
      update!(ctx, :seed, &%{&1 | "state" => "installed", "host_id" => @other})
      set!(ctx, get: %{raw: "not asked"})
      start!(ctx)
      assert SeedDelivery.host(ctx.state) == :other_host
      assert BaselineAppliance.sent(ctx.vm) == []
      assert records(ctx) == []
    end

    test "a lost reader key stops the seed and not the baseline", ctx do
      pid = start!(ctx)
      File.rm_rf!(Path.join(ctx.state.state_dir, "server/exos-reader"))
      :ok = StoreFixtures.projects!(ctx.state, ctx.uid)
      check(ctx, pid)
      assert SeedDelivery.problem(ctx.state) == {:reader_key, :missing}
      assert [_, _, {:baseline, _}] = BaselineAppliance.sent(ctx.vm)
    end

    test "exOS is asked again soon after a baseline, and later after a failure", ctx do
      pid = start!(ctx)
      :ok = StoreFixtures.projects!(ctx.state, ctx.uid)
      check(ctx, pid)
      assert timer(pid) in 1..6_000
      # A kick before exOS has read it does not put that off, but only once.
      check(ctx, pid)
      assert timer(pid) in 1..6_000
      check(ctx, pid)
      assert timer(pid) > 3_000_000
      set!(ctx, file: nil)
      check(ctx, pid)
      assert timer(pid) in 1..6_000
      # Asked soon only once.
      set!(ctx, file: nil)
      check(ctx, pid)
      assert timer(pid) > 3_000_000
      set!(ctx, file: nil, put: %{raw: ""})
      check(ctx, pid)
      assert :sys.get_state(pid).failures == 1
    end
  end

  test "no log line and no event has a project, and no record a text of the VM", ctx do
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: :warning) end)
    :ok = StoreFixtures.projects!(ctx.state, ctx.uid, ["MARK-project"])

    log =
      capture_log(fn ->
        pid = start!(ctx)
        refuse!(ctx, List.last(baselines(ctx)), "MARK-reason", 0)
        check(ctx, pid)
        refuse!(ctx, List.last(baselines(ctx)), "MARK-reason", 0)
        check(ctx, pid)
        set!(ctx, file: nil, put: %{status: 503, body: %{error: %{message: "MARK-error"}}})
        check(ctx, pid)
        ref = Process.monitor(pid)
        Process.exit(pid, :crash)
        assert_receive {:DOWN, ^ref, _, _, _}
      end)

    assert log =~ "exOS refused the baseline (unknown)"
    assert log =~ "Baseline for exOS delivered"
    refute log =~ "MARK"

    rows =
      run(ctx, fn ->
        for query <- ["exos_baselines", "events WHERE record = 'exos_baselines'"],
            do: Repo.query!("SELECT * FROM #{query}").rows
      end)

    text = inspect(rows, limit: :infinity, printable_limit: :infinity)
    refute text =~ "MARK-reason"
    refute text =~ "MARK-error"
    # Only the record itself, because a closed project can have to stay.
    refute inspect(List.last(rows), limit: :infinity, printable_limit: :infinity) =~ "MARK"
  end

  test "a release calls it with the served state, and nothing without one", ctx do
    config = Config.Reader.read!("config/prod.exs", env: :prod, target: :host)
    delivery = config[:macus][SeedDelivery]
    assert delivery[:baseline] == {BaselineDelivery, :bring_in_line, []}
    assert BaselineDelivery.bring_in_line(ctx.client) == :failed
    Macus.TestSupport.AuthFixtures.configure!(ctx.state.state_dir, ctx.uid)
    assert BaselineDelivery.bring_in_line(ctx.client) == :delivered
  end

  # The process as a release starts it. Only the state is given here, and no
  # check comes by itself.
  defp start!(ctx) do
    args = [ctx.state, ctx.uid]

    Application.put_env(:macus, SeedDelivery,
      seed: {Identity, :seed, args},
      compare: {Identity, :compare, args},
      baseline: {BaselineDelivery, :bring_in_line, [ctx.state]},
      settle: {Identity, :settle, args},
      interval_ms: 3_600_000
    )

    on_exit(fn -> Application.delete_env(:macus, SeedDelivery) end)
    [spec] = SeedDelivery.child_specs(struct(Macus.Gateway, state: ctx.state, uid: ctx.uid))
    pid = start_supervised!(spec)
    settled(pid)
  end

  defp check(ctx, pid) do
    SeedDelivery.kick(ctx.state)
    settled(pid)
  end

  # A delivered seed is followed by one more check at once.
  defp settled(pid) do
    if :sys.get_state(pid).outcome == :delivered,
      do: Process.sleep(1) && settled(pid),
      else: pid
  end

  defp timer(pid), do: Process.read_timer(:sys.get_state(pid).timer)

  defp deliver(ctx), do: BaselineDelivery.bring_in_line(ctx.state, ctx.client)
  defp baselines(ctx), do: BaselineAppliance.baselines(ctx.vm)
  defp look(ctx), do: BaselineAppliance.look(ctx.vm)
  defp set!(ctx, changes), do: BaselineAppliance.set!(ctx.vm, changes)

  defp update!(ctx, key, fun),
    do: set!(ctx, [{key, fun.(BaselineAppliance.get(ctx.vm, key))}])

  # Sent, read by exOS and in force.
  defp active!(ctx) do
    :delivered = deliver(ctx)
    look(ctx)
    :active = deliver(ctx)
    List.last(baselines(ctx))
  end

  # What says nothing about `bytes`: no report while exOS is stopped, a moment in
  # which exOS could not read, and reports about other bytes or another host.
  defp silent(bytes) do
    ours = %{
      ["target"] => @host,
      ["document", "sha256"] => BaselineAppliance.sha256(bytes),
      ["highest_revision"] => revision(bytes)
    }

    [
      nil,
      BaselineAppliance.fixture(
        "refused",
        Map.put(ours, ["document", "reason"], "policy_unavailable")
      ),
      BaselineAppliance.fixture("refused", Map.delete(ours, ["document", "sha256"])),
      BaselineAppliance.fixture("refused", Map.delete(ours, ["target"]))
    ]
  end

  defp refuse!(ctx, bytes, reason, highest) do
    report =
      BaselineAppliance.fixture("refused", %{
        ["target"] => @host,
        ["document", "sha256"] => BaselineAppliance.sha256(bytes),
        ["document", "reason"] => reason,
        ["highest_revision"] => highest
      })

    set!(ctx, report: report)
  end

  defp revision(bytes), do: Jason.decode!(bytes)["revision"]
  defp projects(bytes), do: hd(Jason.decode!(bytes)["grants"])["namespaces"]
  defp content(bytes), do: bytes |> Jason.decode!() |> Map.delete("revision")

  defp records(ctx) do
    run(ctx, fn ->
      Repo.all(from b in ExOSBaseline, order_by: b.id, select: {b.revision, b.current_state})
    end)
  end

  defp events(ctx) do
    system = run(ctx, fn -> Actor.system().id end)

    events =
      run(ctx, fn ->
        Repo.all(
          from e in Event.of(ExOSBaseline),
            join: b in ExOSBaseline,
            on: b.id == e.record_id,
            order_by: e.id,
            select: {b.revision, e}
        )
      end)

    for {revision, event} <- events do
      assert event.actor_id == system
      {revision, event.name, Map.get(event.metadata, :comment)}
    end
  end

  defp trigger!(ctx, table) do
    run(ctx, fn ->
      Repo.query!(
        "CREATE TRIGGER stop BEFORE INSERT ON #{table} BEGIN SELECT RAISE(ABORT, 'stop'); END"
      )
    end)

    :ok
  end

  defp restart!(ctx) do
    for spec <- Store.child_specs(ctx.store),
        do: stop_supervised(Supervisor.child_spec(spec, []).id)

    assert Store.repo(ctx.state) == nil
    StoreFixtures.start!(ctx.state, ctx.uid)
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
