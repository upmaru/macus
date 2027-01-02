defmodule Macus.Incus.Access.DeliveryTest do
  # Not async: the log is captured.
  use ExUnit.Case, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Macus.{Configuration, Incus, Repo, Store}
  alias Macus.Access.Projects
  alias Macus.ExOS.{Identity, Key, SeedDelivery}
  alias Macus.Runtime.Client
  alias Macus.Store.{ExOSAccess, ExOSCertificate, ExOSIdentity, ProjectList, WorkloadRoutes}
  alias Macus.TestSupport.{AccessProgram, HTTPFixture, StoreFixtures}

  @interval 20

  setup do
    root = Path.join("/private/tmp", "mc-list-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "server"))
    for path <- [root, Path.join(root, "server")], do: File.chmod!(path, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    uid = File.stat!(root).uid
    {:ok, state} = Configuration.new(root)
    {:ok, client} = Client.new(state, uid)
    {:ok, key} = Key.create(state, uid)
    StoreFixtures.start!(state, uid)
    StoreFixtures.projects!(state, uid)

    vm = start_supervised!(%{id: :vm, start: {AccessProgram, :start_link, [key]}})
    # What health says about the seed and the data disk.
    disk = start_supervised!({Agent, fn -> %{"state" => "absent", "host_id" => nil} end})

    fixture =
      start_supervised!(
        {HTTPFixture,
         transport: :gen_tcp,
         path: Configuration.runtime_socket(state),
         handler: &answer(vm, disk, &1)}
      )

    values = %{host_id: "host-1", domain: "macus.internal", target: "t", gateway: "macus"}

    %{
      state: state,
      uid: uid,
      client: client,
      vm: vm,
      disk: disk,
      fixture: fixture,
      seed: {:ok, Map.merge(values, %{keys: [key], reader: nil})}
    }
  end

  describe "agent projects delivered to the appliance" do
    test "after a start the same list goes again, and no record is made", ctx do
      start!(ctx)
      eventually(fn -> in_force?(ctx) end)
      settled(ctx)
      assert [%{"revision" => 1, "generation" => 1, "projects" => ["agents"]}] = sent(ctx)
      before = records(ctx)
      assert [{1, "confirmed"}] = lists(ctx)

      for n <- 2..3 do
        AccessProgram.restart(ctx.vm)
        eventually(fn -> length(sent(ctx)) == n and in_force?(ctx) end)
        assert List.last(sent(ctx))["start"] == AccessProgram.get(ctx.vm, :start)
      end

      settled(ctx)
      assert Enum.map(sent(ctx), & &1["revision"]) == [1, 1, 1]
      assert length(Enum.uniq_by(sent(ctx), & &1["start"])) == 3
      assert records(ctx) == before
    end

    test "the projects are covered before the switch, and no agent changes its path", ctx do
      start!(ctx)
      eventually(fn -> in_force?(ctx) end)
      {:ok, _} = run(ctx, fn -> Projects.set(ctx.uid, ["builds", "agents"]) end)
      eventually(fn -> covered(ctx) == ["agents", "builds"] end)
      assert List.last(sent(ctx))["revision"] == 2
      assert run(ctx, &WorkloadRoutes.current/0) == "direct"
    end

    @tag :capture_log
    test "a successful report just before an outage cannot let the next list through", ctx do
      start!(ctx)
      first_certificate!(ctx)
      stop_supervised!(:delivery)
      {:ok, _} = run(ctx, fn -> Projects.set(ctx.uid, []) end)

      # The source of the seed runs between the successful GET and the PUT.
      start!(ctx, {__MODULE__, :outage_after_report, [ctx.vm, ctx.seed]})
      eventually(fn -> List.last(sent(ctx))["projects"] == [] end)
      assert AccessProgram.covered(ctx.vm) == ["agents"]
      assert run(ctx, &ExOSAccess.closing/0) == ["agents"]

      assert %{status: 503} =
               AccessProgram.answer(ctx.vm, %{method: "GET", target: "/exos/incus-access"})
    end

    test "during an upgrade nothing is recorded or sent", ctx do
      # The daemon refuses the report as well while an operation runs.
      AccessProgram.available(ctx.vm, false)
      start!(ctx)
      settled(ctx)
      assert {sent(ctx), lists(ctx)} == {[], []}

      AccessProgram.available(ctx.vm, true)
      eventually(fn -> in_force?(ctx) end)
    end

    @tag :capture_log
    test "after a lost answer the report says whether to send again", ctx do
      AccessProgram.change(ctx.vm, answer: :lost)

      log =
        capture_log(fn ->
          start!(ctx)
          eventually(fn -> lists(ctx) == [{1, "confirmed"}] end)
          settled(ctx)
        end)

      assert length(sent(ctx)) == 1
      assert log =~ "no success reported"

      # This one did not arrive, so it is sent again, with the same number.
      AccessProgram.change(ctx.vm, answer: :dropped)
      {:ok, _} = run(ctx, fn -> Projects.set(ctx.uid, ["builds"]) end)
      eventually(fn -> length(sent(ctx)) == 2 end)
      AccessProgram.change(ctx.vm, answer: :given)
      eventually(fn -> covered(ctx) == ["builds"] end)
      assert sent(ctx) |> Enum.drop(1) |> Enum.map(& &1["revision"]) |> Enum.uniq() == [2]
      eventually(fn -> lists(ctx) == [{1, "superseded"}, {2, "confirmed"}] end)
    end

    test "a replaced certificate from a backup is replaced again before it covers a project",
         ctx do
      start!(ctx)
      old = first_certificate!(ctx)
      {:ok, %ExOSCertificate{}} = run(ctx, fn -> ExOSAccess.replace(ctx.uid) end)
      eventually(fn -> List.last(sent(ctx))["revoked"] == [old] end)
      settled(ctx)
      assert [{^old, "replaced"}, {new, "current"}] = shown(ctx)
      stop_supervised!(:delivery)

      AccessProgram.restart(ctx.vm)
      backup = %{"revision" => 1, "generation" => 1, "projects" => ["agents"], "revoked" => []}

      AccessProgram.change(ctx.vm,
        seen: backup,
        certificate: AccessProgram.certificate("made-1", 1)
      )

      count = length(sent(ctx))
      start!(ctx)
      eventually(fn -> in_force?(ctx) end)
      settled(ctx)

      # The first list to arrive already asks for another one.
      assert %{"generation" => 2} = Enum.at(sent(ctx), count)
      assert AccessProgram.get(ctx.vm, :certificate) == AccessProgram.certificate("made-3", 2)
      assert List.last(sent(ctx))["revoked"] == Enum.sort([old, new])
      assert [{^old, "replaced"}, {^new, "gone"}, {_, "current"}] = shown(ctx)
    end

    test "a certificate that was lost is revoked, and can come back", ctx do
      start!(ctx)
      first = first_certificate!(ctx)

      AccessProgram.change(ctx.vm, certificate: AccessProgram.certificate("other", 1))
      other = AccessProgram.fingerprint("other")
      eventually(fn -> List.last(sent(ctx))["revoked"] == [first] end)
      eventually(fn -> shown(ctx) == [{first, "gone"}, {other, "current"}] end)

      AccessProgram.change(ctx.vm, certificate: AccessProgram.certificate("made-1", 1))
      eventually(fn -> List.last(sent(ctx))["revoked"] == [other] end)
      settled(ctx)
      assert shown(ctx) == [{first, "current"}, {other, "gone"}]
      # Nobody asked for another certificate.
      assert Enum.uniq(Enum.map(sent(ctx), & &1["generation"])) == [1]
    end
  end

  describe "the data disk" do
    @other "macus-" <> String.duplicate("0a", 16)

    setup ctx do
      # A new disk, for which Macus made its host ID.
      :ok = Identity.settle(ctx.state, ctx.uid, %{"state" => "absent", "host_id" => nil})
      {:ok, %{host_id: host}} = Identity.seed(ctx.state, ctx.uid)
      AccessProgram.change(ctx.vm, host: host)
      args = [ctx.state, ctx.uid]
      source = for name <- [:seed, :compare, :settle, :signer], do: {name, {Identity, name, args}}
      Application.put_env(:macus, SeedDelivery, source ++ [interval_ms: @interval])
      Application.put_env(:macus, Incus.Access.Delivery, interval_ms: @interval)

      on_exit(fn ->
        for m <- [SeedDelivery, Incus.Access.Delivery], do: Application.delete_env(:macus, m)
      end)

      %{host: host}
    end

    @tag :capture_log
    test "the owner and switch never use another disk's report", ctx do
      disk!(ctx, ctx.host)
      seed_delivery!(ctx)
      pid = compare!(ctx)
      eventually(fn -> in_force?(ctx) end)
      assert %{"state" => "ready"} = run(ctx, fn -> Incus.Access.show(ctx.state) end)
      assert Incus.Access.missing(ctx.state) == []

      disk!(ctx, @other)
      eventually(fn -> :sys.get_state(pid).outcome == :other_host end)
      assert_blocked(ctx, :other_host)
    end

    for {word, unverified} <- [{"waiting", :unknown}, {"unavailable", :other_host}] do
      @tag :capture_log
      test "#{word} starts its minute again after an unverified host", ctx do
        startup_warning(ctx, unquote(word), unquote(unverified))
      end
    end

    defp startup_warning(ctx, word, unverified) do
      {seed, pid} = start_checks!(ctx, word)
      assert %{seen: {^word, _}} = Incus.Access.Delivery.registered(ctx.state)
      age_warning!(ctx, pid)
      check_disk!(ctx, seed, ctx.host)
      Incus.Access.Delivery.kick(ctx.state)
      :sys.get_state(pid)
      show = fn -> run(ctx, fn -> Incus.Access.show(ctx.state) end) end
      assert %{"problems" => [%{"code" => ^word}]} = show.()

      if unverified == :unknown do
        Agent.update(ctx.disk, fn _ -> %{"state" => "absent"} end)
        SeedDelivery.kick(ctx.state)
        :sys.get_state(seed)
        Incus.Access.Delivery.kick(ctx.state)
        :sys.get_state(pid)
      else
        # The gap can fall entirely between two delivery checks.
        check_disk!(ctx, seed, @other)
      end

      assert SeedDelivery.host(ctx.state) == unverified
      assert Incus.Access.Delivery.registered(ctx.state).seen == nil
      check_disk!(ctx, seed, ctx.host)
      assert %{"state" => ^word, "problems" => []} = show.()
      Incus.Access.Delivery.kick(ctx.state)
      :sys.get_state(pid)
      assert %{seen: {^word, _}} = Incus.Access.Delivery.registered(ctx.state)
      assert %{"state" => ^word, "problems" => []} = show.()
    end

    # Check only when asked. No clock or live appliance is needed.
    defp start_checks!(ctx, word) do
      disk!(ctx, ctx.host)
      AccessProgram.change(ctx.vm, mode: %{state: word})

      for module <- [SeedDelivery, Incus.Access.Delivery] do
        env = Application.fetch_env!(:macus, module)
        Application.put_env(:macus, module, Keyword.put(env, :interval_ms, 3_600_000))
      end

      seed = seed_delivery!(ctx)
      :sys.get_state(seed)
      pid = compare!(ctx)
      :sys.get_state(pid)
      {seed, pid}
    end

    defp check_disk!(ctx, seed, host) do
      disk!(ctx, host)
      SeedDelivery.kick(ctx.state)
      :sys.get_state(seed)
      assert SeedDelivery.host(ctx.state) == if(host == ctx.host, do: :ok, else: :other_host)
    end

    # A minute on the same verified disk should still give the warning.
    defp age_warning!(ctx, pid) do
      key = {Incus.Access.Delivery, Configuration.gateway_dir(ctx.state)}

      :sys.replace_state(pid, fn state ->
        Registry.update_value(Store.registry(), key, fn %{seen: {word, since}} = value ->
          %{value | seen: {word, since - 61_000}}
        end)

        state
      end)
    end

    @tag :capture_log
    test "neither the owner nor delivery uses an answer across a gap in host verification", ctx do
      {seed, pid} = start_checks!(ctx, "unavailable")
      AccessProgram.change(ctx.vm, mode: :ready)
      parent = self()

      :sys.replace_state(ctx.fixture, fn fixture ->
        handler = fn request ->
          answer = fixture.handler.(request)

          if request.target == "/exos/incus-access" do
            send(parent, {:reading, self()})

            receive do
              :release -> :ok
            after
              3_000 -> flunk("the fixture did not release the report")
            end
          end

          answer
        end

        %{fixture | handler: handler}
      end)

      status = Task.async(fn -> run(ctx, fn -> Incus.Access.show(ctx.state) end) end)
      assert_receive {:reading, owner}, 2_000
      Incus.Access.Delivery.kick(ctx.state)
      assert_receive {:reading, delivery}, 2_000
      check_disk!(ctx, seed, @other)
      check_disk!(ctx, seed, ctx.host)
      send(owner, :release)
      send(delivery, :release)
      assert %{"problems" => [%{"code" => "host_unverified"}]} = Task.await(status)
      assert :sys.get_state(pid).outcome == :not_ready
      assert sent(ctx) == []
      assert run(ctx, &ExOSAccess.list/0) == nil
    end

    test "an unverified disk cannot supply a report or trigger replacement", ctx do
      compare!(ctx)
      assert_blocked(ctx, :host_unverified)
      AccessProgram.change(ctx.vm, runtime: nil)
      assert_blocked(ctx, :host_unverified)

      # A stopped runtime can still have the owner's request waiting for it.
      AccessProgram.change(ctx.vm, runtime: "stopped")

      assert {:ok, %{off: true, replaced: false}} =
               run(ctx, fn -> Incus.Access.replace(ctx.state, ctx.uid, true, wait_ms: 0) end)

      assert sent(ctx) == []
      assert run(ctx, &ExOSAccess.replacing?/0)
    end

    defp assert_blocked(ctx, reason) do
      before = {records(ctx), AccessProgram.get(ctx.vm, :reads), sent(ctx)}

      code = Atom.to_string(reason)

      assert %{
               "state" => "unavailable",
               "projects" => [],
               "certificate" => nil,
               "problems" => [%{"code" => ^code}],
               "notes" => []
             } =
               run(ctx, fn -> Incus.Access.show(ctx.state) end)

      assert Incus.Access.missing(ctx.state) == [:incus_access]
      view = %{reach: fn _, _ -> %{"agents" => "working"} end}
      limited = run(ctx, fn -> Incus.Access.limit(view, ctx.state) end)
      assert limited.reach.("claude", "look") == %{"agents" => "unknown"}

      assert {:error, ^reason} =
               run(ctx, fn -> Incus.Access.replace(ctx.state, ctx.uid, true, wait_ms: 0) end)

      assert {records(ctx), AccessProgram.get(ctx.vm, :reads), sent(ctx)} == before
      refute run(ctx, &ExOSAccess.replacing?/0)
    end

    test "of another installation: nothing is asked, recorded or sent until it is gone", ctx do
      disk!(ctx, @other)

      log =
        capture_log(fn ->
          seed_delivery!(ctx)
          eventually(fn -> SeedDelivery.host(ctx.state) == :other_host end)
          pid = compare!(ctx)
          eventually(fn -> :sys.get_state(pid).outcome == :other_host end)
          Process.sleep(10 * @interval)
        end)

      assert [_, _] = String.split(log, "the data disk belongs to another Macus")
      refute log =~ @other or log =~ ctx.host
      assert untouched?(ctx)

      # The right disk is back.
      disk!(ctx, ctx.host)
      eventually(fn -> sent(ctx) != [] end)
      assert hd(sent(ctx))["target"] == ctx.host
    end

    test "is compared before the first request, also right after a start", ctx do
      disk!(ctx, @other)
      pid = compare!(ctx)
      Process.sleep(10 * @interval)
      assert :sys.get_state(pid).outcome == :not_ready
      assert HTTPFixture.requests(ctx.fixture) == []

      capture_log(fn ->
        seed_delivery!(ctx)
        eventually(fn -> :sys.get_state(pid).outcome == :other_host end)
      end)

      assert untouched?(ctx)
    end

    test "whose host the appliance does not name gets nothing", ctx do
      Agent.update(ctx.disk, fn _ -> %{"state" => "absent"} end)
      seed_delivery!(ctx)
      pid = compare!(ctx)
      eventually(fn -> health_reads(ctx) >= 4 end)
      assert {SeedDelivery.host(ctx.state), :sys.get_state(pid).outcome} == {:unknown, :not_ready}
      assert untouched?(ctx)
    end

    @tag :capture_log
    test "of this host gets its list also if exOS does not take the seed", ctx do
      # `answer/3` refuses every seed, as after a failed restart of exOS.
      disk!(ctx, ctx.host)
      seed_delivery!(ctx)
      compare!(ctx)
      eventually(fn -> sent(ctx) != [] end)
      assert SeedDelivery.host(ctx.state) == :ok
    end

    for {name, reason} <- [{"deleted", :missing}, {"damaged", :invalid}] do
      @tag :capture_log
      test "of this host: with a #{name} reader key a closed project leaves the VM, and no seed goes",
           ctx do
        disk!(ctx, ctx.host)
        {:ok, _} = run(ctx, fn -> Projects.set(ctx.uid, ["agents", "builds"]) end)
        [file] = Path.wildcard(Path.join(ctx.state.state_dir, "server/exos-reader/*.key"))
        if unquote(reason) == :missing, do: File.rm!(file), else: File.write!(file, "damaged")

        seed_delivery!(ctx)
        compare!(ctx)
        eventually(fn -> in_force?(ctx) end)
        assert covered(ctx) == ["agents", "builds"]

        {:ok, _} = run(ctx, fn -> Projects.set(ctx.uid, ["agents"]) end)
        eventually(fn -> covered(ctx) == ["agents"] end)
        eventually(fn -> lists(ctx) == [{1, "superseded"}, {2, "confirmed"}] end)

        # The seed was tried again at this moment, and the key is still lost.
        SeedDelivery.kick(ctx.state)
        reads = health_reads(ctx)
        eventually(fn -> health_reads(ctx) > reads end)
        assert SeedDelivery.problem(ctx.state) == {:reader_key, unquote(reason)}
        assert SeedDelivery.host(ctx.state) == :ok
        assert seeds(ctx) == 0
        assert %{"state" => "ready"} = run(ctx, fn -> Incus.Access.show(ctx.state) end)
        assert Incus.Access.missing(ctx.state) == []
      end
    end

    @tag :capture_log
    test "of this host gets nothing without the signing key", ctx do
      disk!(ctx, ctx.host)
      run(ctx, fn -> ExOSIdentity.move_host!("install") end)
      File.rm!(Path.join(ctx.state.state_dir, "server/exos-signing.key"))
      seed_delivery!(ctx)
      pid = compare!(ctx)
      eventually(fn -> :sys.get_state(pid).outcome == :no_seed end)
      assert {sent(ctx), seeds(ctx), records(ctx)} == {[], 0, [[], [], [], []]}
    end

    @tag :capture_log
    test "gets nothing if only `settle` is configured, because nothing compared the host", ctx do
      disk!(ctx, ctx.host)
      env = Application.get_env(:macus, SeedDelivery)
      Application.put_env(:macus, SeedDelivery, Keyword.delete(env, :compare))
      seed_delivery!(ctx)
      pid = compare!(ctx)
      eventually(fn -> seeds(ctx) >= 2 end)
      assert {SeedDelivery.host(ctx.state), :sys.get_state(pid).outcome} == {:unknown, :not_ready}
      assert sent(ctx) == []
    end

    defp seeds(ctx),
      do: Enum.count(HTTPFixture.requests(ctx.fixture), &(&1.target == "/exos/seed"))

    defp disk!(ctx, host),
      do: Agent.update(ctx.disk, fn _ -> %{"state" => "absent", "host_id" => host} end)

    # Both as a serving gateway starts them.
    defp seed_delivery!(ctx), do: serve!(ctx, SeedDelivery)
    defp compare!(ctx), do: serve!(ctx, Incus.Access.Delivery)

    defp serve!(ctx, module) do
      [spec] = module.child_specs(struct(Macus.Gateway, state: ctx.state, uid: ctx.uid))
      start_supervised!(spec)
    end

    defp untouched?(ctx) do
      asked = for r <- HTTPFixture.requests(ctx.fixture), r.target != "/runtime/health", do: r
      {asked, records(ctx)} == {[], [[], [], [], []]}
    end

    defp health_reads(ctx),
      do: Enum.count(HTTPFixture.requests(ctx.fixture), &(&1.target == "/runtime/health"))
  end

  test "without a report nothing is recorded or sent", ctx do
    marked = %{state: "ready", revision: 1, projects: ["SECRET"]}

    log =
      capture_log(fn ->
        for mode <- [
              503,
              400,
              :failing,
              %{state: "absent"},
              %{state: "unavailable"},
              %{state: "unknown"},
              # The VM has no seed yet.
              %{state: "waiting"},
              marked,
              ["SECRET"]
            ] do
          AccessProgram.change(ctx.vm, mode: mode)
          start!(ctx)
          settled(ctx)
          stop_supervised!(:delivery)
          assert {mode, sent(ctx), records(ctx)} == {mode, [], [[], [], [], []]}
        end
      end)

    refute log =~ "SECRET"
  end

  test "never uses public health", ctx do
    start!(ctx)
    eventually(fn -> in_force?(ctx) end)
    settled(ctx)
    targets = for request <- HTTPFixture.requests(ctx.fixture), do: request.target
    assert Enum.uniq(targets) == ["/exos/incus-access"]
  end

  test "a stop before sending sends the stored list, and one after it nothing", ctx do
    # The list was stored, and the server stopped.
    {:ok, %{list: list}} =
      run(ctx, fn ->
        ExOSAccess.next(%{"state" => "waiting", "start" => AccessProgram.get(ctx.vm, :start)})
      end)

    assert sent(ctx) == []

    # It arrived, and the server stopped before it had the answer.
    AccessProgram.change(ctx.vm, answer: :lost)
    capture_log(fn -> start!(ctx) && eventually(fn -> in_force?(ctx) end) end)
    stop_supervised!(:delivery)
    assert [%{"revision" => 1}] = sent(ctx)

    start!(ctx)
    eventually(fn -> lists(ctx) == [{1, "confirmed"}] end)
    settled(ctx)
    assert length(sent(ctx)) == 1
    assert run(ctx, &ExOSAccess.list/0).id == list.id
  end

  test "a new store goes on above the numbers of the VM and replaces nothing", ctx do
    AccessProgram.change(ctx.vm,
      seen: %{"revision" => 41, "generation" => 5, "projects" => ["old"], "revoked" => []},
      certificate: AccessProgram.certificate("a", 5)
    )

    start!(ctx)
    eventually(fn -> in_force?(ctx) end)
    settled(ctx)
    assert [%{"revision" => 42, "generation" => 5, "revoked" => []}] = sent(ctx)
    assert AccessProgram.get(ctx.vm, :certificate).name == "a"
  end

  describe "a new store and a damaged state in the VM" do
    # What the disk still names: some earlier generations, or nothing at all.
    for {name, known} <- [{"generations", [3, 1_700_000_000]}, {"no generation", []}] do
      test "that names #{name} ends with one request of the owner", ctx do
        AccessProgram.change(ctx.vm, damaged: unquote(known))
        start!(ctx)
        eventually(fn -> in_force?(ctx) end)
        settled(ctx)

        # Macus does not raise the generation by itself.
        assert [%{"generation" => 1}] = sent(ctx)
        assert certificates(ctx) == []
        stop_supervised!(:delivery)

        # The owner asks while the VM is off.
        {:ok, _} = run(ctx, fn -> ExOSAccess.replace(ctx.uid) end)
        AccessProgram.restart(ctx.vm)
        start!(ctx)
        eventually(fn -> match?([%{current_state: "current"}], certificates(ctx)) end)
        settled(ctx)

        assert [%{"generation" => 1}, %{"generation" => 1}, %{"generation" => asked}] = sent(ctx)
        assert AccessProgram.get(ctx.vm, :certificate).generation == asked
        assert covered(ctx) == ["agents"]
        assert run(ctx, &ExOSAccess.replacement/0) == nil
      end
    end
  end

  test "one check sends every list that follows from an answer, and at most four", ctx do
    AccessProgram.change(ctx.vm, damaged: [3])
    {:ok, _} = run(ctx, fn -> ExOSAccess.replace(ctx.uid) end)
    start!(ctx, nil, 60_000)
    eventually(fn -> match?([%{current_state: "current"}], certificates(ctx)) end)
    assert AccessProgram.get(ctx.vm, :reads) == 1
    assert length(sent(ctx)) == 2
    stop_supervised!(:delivery)

    # A VM that says yes and does not take it gets no endless lists.
    AccessProgram.restart(ctx.vm)
    AccessProgram.change(ctx.vm, answer: :ignored)

    log =
      capture_log(fn ->
        pid = start!(ctx, nil, 60_000)
        assert %{outcome: :failed, failures: 1} = :sys.get_state(pid)
      end)

    assert log =~ "no success reported"
    assert length(sent(ctx)) == 6
  end

  test "waits longer after more failures and logs one kind once, without a value", ctx do
    for {status, text} <- [{400, "the appliance refused it"}, {503, "no success reported"}] do
      AccessProgram.change(ctx.vm, answer: status)
      count = length(sent(ctx))

      log =
        capture_log(fn ->
          pid = start!(ctx)
          eventually(fn -> length(sent(ctx)) >= count + 3 end)
          assert :sys.get_state(pid).failures >= 3
          stop_supervised!(:delivery)
        end)

      assert [_, _] = String.split(log, text)
      for value <- ["SECRET", "agents", "v1."], do: refute(log =~ value)
    end

    # The same list each time, and still not confirmed.
    assert lists(ctx) == [{1, "sent"}]

    assert Enum.map(0..6, &Incus.Access.Delivery.delay(30_000, &1)) ==
             [30_000, 30_000, 60_000, 120_000, 240_000, 300_000, 300_000]
  end

  test "is asked for at once, also while it waits after failures, and keeps one timer", ctx do
    assert Incus.Access.Delivery.kick(ctx.state) == :ok
    AccessProgram.change(ctx.vm, answer: 503)

    capture_log(fn ->
      pid = start!(ctx, nil, 60_000)
      assert %{failures: 1, timer: first} = :sys.get_state(pid)
      Incus.Access.Delivery.kick(ctx.state)
      assert %{failures: 2, timer: second} = :sys.get_state(pid)
      assert Process.read_timer(first) == false

      AccessProgram.change(ctx.vm, answer: :given)
      Incus.Access.Delivery.kick(ctx.state)
      assert %{failures: 0, timer: third} = :sys.get_state(pid)
      assert in_force?(ctx)
      assert Process.read_timer(second) == false
      assert Process.read_timer(third) in 1..60_000
    end)
  end

  test "a missing or failing source of the seed records and sends nothing", ctx do
    for source <- [
          {Function, :identity, [{:error, :missing}]},
          {Function, :identity, [{:ok, %{host_id: "SECRET"}}]},
          {:erlang, :error, ["SECRET"]},
          {:erlang, :exit, ["SECRET"]},
          {:erlang, :throw, ["SECRET"]}
        ] do
      log =
        capture_log(fn ->
          pid = start!(ctx, source)
          settled(ctx, 2)
          assert Process.alive?(pid)
          stop_supervised!(:delivery)
        end)

      assert log =~ "List of agent projects not delivered"
      refute log =~ "SECRET"
    end

    assert {sent(ctx), lists(ctx)} == {[], []}
  end

  test "starts only for a serving gateway with a configured seed", ctx do
    gateway = struct(Macus.Gateway, state: ctx.state, uid: ctx.uid)
    assert Incus.Access.Delivery.child_specs(nil) == []
    assert Incus.Access.Delivery.child_specs(gateway) == []

    Application.put_env(:macus, SeedDelivery, seed: {Function, :identity, [:error]})
    on_exit(fn -> Application.delete_env(:macus, SeedDelivery) end)
    assert Incus.Access.Delivery.child_specs(nil) == []
    assert [{Incus.Access.Delivery, opts}] = Incus.Access.Delivery.child_specs(gateway)
    assert {opts[:client], opts[:state]} == {ctx.client, ctx.state}
    refute opts[:compares_host]

    source = [seed: {Function, :identity, [:error]}, settle: {Function, :identity, []}]
    Application.put_env(:macus, SeedDelivery, source)
    assert [{Incus.Access.Delivery, opts}] = Incus.Access.Delivery.child_specs(gateway)
    assert opts[:compares_host]
  end

  test "a release compares the host" do
    config = Config.Reader.read!(Path.expand("../../../../config/prod.exs", __DIR__), env: :prod)
    source = config[:macus][SeedDelivery]

    for name <- [:seed, :compare, :settle, :signer],
        do: assert(source[name] == {Identity, name, []})
  end

  def outage_after_report(vm, seed) do
    AccessProgram.available(vm, false)
    seed
  end

  defp start!(ctx, seed \\ nil, interval \\ @interval) do
    seed = seed || {Function, :identity, [ctx.seed]}
    opts = [state: ctx.state, client: ctx.client, seed: seed, interval_ms: interval]
    start_supervised!({Incus.Access.Delivery, opts}, id: :delivery)
  end

  defp answer(_vm, disk, %{target: "/runtime/health"}),
    do: %{status: 200, body: %{exos_seed: Agent.get(disk, & &1)}}

  defp answer(_vm, _disk, %{target: "/exos/seed"}), do: %{status: 503, body: %{}}
  defp answer(vm, _disk, request), do: AccessProgram.answer(vm, request)

  defp sent(ctx), do: AccessProgram.sent(ctx.vm)

  # The VM can have the list before Macus receives its answer. Macus records
  # the certificate and confirms the list in the same transaction.
  defp first_certificate!(ctx) do
    eventually(fn -> in_force?(ctx) and lists(ctx) == [{1, "confirmed"}] end)
    first = AccessProgram.fingerprint("made-1")
    assert [%{fingerprint: ^first, generation: 1, current_state: "current"}] = certificates(ctx)
    first
  end

  # The VM has the newest list of the store in force.
  defp in_force?(ctx) do
    list = run(ctx, &ExOSAccess.list/0)
    held = AccessProgram.get(ctx.vm, :list)
    list != nil and held != nil and held["revision"] == list.revision
  end

  defp covered(ctx), do: AccessProgram.get(ctx.vm, :list)["projects"]

  defp lists(ctx) do
    run(ctx, fn ->
      Repo.all(from l in ProjectList, order_by: l.id, select: {l.revision, l.current_state})
    end)
  end

  defp certificates(ctx),
    do: run(ctx, fn -> Repo.all(from c in ExOSCertificate, order_by: c.id) end)

  defp shown(ctx), do: for(c <- certificates(ctx), do: {c.fingerprint, c.current_state})

  defp records(ctx) do
    run(ctx, fn ->
      for from <- ["project_lists", "exos_certificates"],
          table <- [from, "events WHERE record = '#{from}'"],
          do: Repo.query!("SELECT * FROM #{table} ORDER BY id").rows
    end)
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)

  # The report was read again this many times, so a needless list would have shown.
  defp settled(ctx, reads \\ 4) do
    before = AccessProgram.get(ctx.vm, :reads)
    eventually(fn -> AccessProgram.get(ctx.vm, :reads) >= before + reads end)
  end

  defp eventually(check, left \\ 300) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("did not happen")
      true -> Process.sleep(10) && eventually(check, left - 1)
    end
  end
end
