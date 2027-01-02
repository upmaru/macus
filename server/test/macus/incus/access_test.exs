defmodule Macus.Incus.AccessTest do
  @moduledoc """
  What the owner is told about the access of exOS to Incus, and the replacement
  of its certificate. `AccessProgram` stands for the VM and is no evidence for it.
  """

  use ExUnit.Case, async: true

  import Ecto.Query

  @moduletag :capture_log

  alias Macus.{Configuration, Incus, Repo, Store}
  alias Macus.Access.{Agents, Projects}
  alias Macus.ExOS.Key
  alias Macus.Store.{Event, ExOSCertificate, ExOSReplacement, ProjectList}
  alias Macus.TestSupport.{AccessProgram, HTTPFixture, StoreFixtures}

  @ends ~D[2036-12-26]

  setup do
    root =
      Path.join("/private/tmp", "mc-ia-#{System.pid()}-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(root, "server"))
    for path <- [root, Path.join(root, "server")], do: File.chmod!(path, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    uid = File.stat!(root).uid
    {:ok, state} = Configuration.new(root)
    {:ok, key} = Key.create(state, uid)
    StoreFixtures.start!(state, uid)
    StoreFixtures.projects!(state, uid, ["agents", "builds"])
    vm = start_supervised!(%{id: :vm, start: {AccessProgram, :start_link, [key]}})
    path = Configuration.runtime_socket(state)
    handler = &AccessProgram.answer(vm, &1)
    daemon = start_supervised!({HTTPFixture, transport: :gen_tcp, path: path, handler: handler})
    [spec] = Macus.Control.child_specs(%Store{state: state, uid: uid, path: ""})
    start_supervised!(spec)
    %{state: state, uid: uid, vm: vm, key: key, daemon: daemon}
  end

  def seed(key), do: {:ok, %{host_id: "host-1", gateway: "macus", keys: [key]}}

  describe "the owner sees" do
    setup :delivered

    test "where exOS can use Incus", ctx do
      assert %{
               "state" => "ready",
               "reason" => nil,
               "projects" => ["agents", "builds"],
               "skipped" => [],
               "replacement_outstanding" => false,
               "problems" => [],
               "certificate" => %{"fingerprint" => fingerprint, "expires_at" => expires_at},
               "notes" => [%{"code" => "ready", "message" => text}]
             } = access(ctx)

      assert fingerprint == AccessProgram.fingerprint("made-1")
      assert expires_at =~ Date.to_iso8601(@ends)
      assert text == "exOS can use Incus in: agents, builds."

      {:ok, _} = run(ctx, fn -> Projects.set(ctx.uid, []) end)
      Incus.Access.Delivery.kick(ctx.state)
      eventually(fn -> AccessProgram.covered(ctx.vm) == [] end)
      assert [%{"message" => text}] = access(ctx)["notes"]
      assert text =~ "you have named none"
    end

    for {reason, text, remedy} <- [
          {"state_damaged", "its certificate is damaged", "macus exos incus-certificate replace"},
          {"entry_removed", "was removed from Incus", "macus exos incus-certificate replace"},
          {"entry_exchanged", "somebody inside the VM may have that key",
           "macus exos incus-certificate replace"},
          {"not_valid", "has expired, or the clock of the VM is wrong",
           "macus exos incus-certificate replace"},
          {"listener_conflict", "a network address that Macus did not set",
           "incus config unset core.https_address"},
          {"listener_unavailable", "or another program uses it", "Stop publishing port 18443"},
          {"incus_unavailable", "Incus does not answer", "macus runtime restart"},
          {"no_authority", "does not have Macus's key", "macus runtime restart"},
          {"made_up <b>", "does not know", "Update Macus"}
        ] do
      test "why it cannot: #{reason}", ctx do
        report =
          Map.merge(report(ctx), %{state: "refused", reason: unquote(reason), projects: []})

        AccessProgram.change(ctx.vm, mode: report)
        code = if unquote(reason) =~ "made_up", do: "other", else: unquote(reason)

        assert %{"state" => "refused", "reason" => ^code, "projects" => [], "notes" => []} =
                 shown = access(ctx)

        assert [%{"code" => ^code, "message" => message}] = shown["problems"]
        assert message =~ "exOS cannot use Incus: "
        assert message =~ unquote(text) and message =~ unquote(remedy)
        refute inspect(shown) =~ "made_up"
      end
    end

    test "a project that is not restricted, or not there", ctx do
      AccessProgram.change(ctx.vm, skip: %{"builds" => "unrestricted"})
      assert %{"state" => "ready", "projects" => ["agents"]} = shown = access(ctx)
      assert shown["skipped"] == [%{"project" => "builds", "reason" => "unrestricted"}]

      assert [%{"code" => "project_unrestricted", "project" => "builds", "message" => text}] =
               shown["problems"]

      assert text =~ "exOS cannot use builds: it is not restricted."
      assert text =~ "macus mcp project close builds"
      assert [%{"message" => "exOS can use Incus in: agents."}] = shown["notes"]

      AccessProgram.change(ctx.vm, skip: %{"agents" => "missing", "builds" => "SECRET"})
      shown = access(ctx)
      assert ["project_missing", "project_other"] = codes(shown)
      assert hd(shown["problems"])["message"] =~ "there is no such project"
      assert hd(shown["problems"])["message"] =~ "macus mcp project close agents"
      refute inspect(shown) =~ "SECRET"
    end

    test "a skipped project never counts as covered, even if named twice", ctx do
      assert Incus.Access.missing(ctx.state) == []
      report = %{report(ctx) | skipped: [%{project: "builds", reason: "missing"}]}
      AccessProgram.change(ctx.vm, mode: report)
      assert Incus.Access.missing(ctx.state) == [:incus_access]
      assert reach(ctx) == %{"agents" => "working", "builds" => "refused"}
      assert %{"projects" => ["agents"], "notes" => [note]} = shown = access(ctx)
      assert codes(shown) == ["project_missing"]
      assert note["message"] == "exOS can use Incus in: agents."
    end

    test "a ready report needs a known list and no extra projects for the switch", ctx do
      current = report(ctx)

      for report <- [
            Map.delete(current, :revision),
            %{current | revision: current.revision + 100}
          ] do
        AccessProgram.change(ctx.vm, mode: report)
        assert Incus.Access.missing(ctx.state) == [:incus_access]
        assert reach(ctx) == %{"agents" => "waiting", "builds" => "waiting"}
        assert %{"projects" => [], "notes" => []} = access(ctx)
      end

      AccessProgram.change(ctx.vm, mode: %{current | projects: current.projects ++ ["other"]})
      assert Incus.Access.missing(ctx.state) == [:incus_access]
      refute inspect(access(ctx)) =~ "other"
    end

    test "the switch waits until the list without a closed project arrives", ctx do
      before = report(ctx)
      AccessProgram.change(ctx.vm, answer: :dropped)
      assert {:ok, ["agents"]} = run(ctx, fn -> Projects.set(ctx.uid, ["agents"]) end)
      # Even before the delivery worker has prepared a new list.
      assert Incus.Access.missing(ctx.state) == [:incus_access]
      check!(ctx)
      assert AccessProgram.covered(ctx.vm) == ["agents", "builds"]
      assert Incus.Access.missing(ctx.state) == [:incus_access]
      assert reach(ctx) == %{"agents" => "working"}

      # Matching names are insufficient if the revision is still the old one.
      AccessProgram.change(ctx.vm, mode: %{before | projects: ["agents"]})
      assert Incus.Access.missing(ctx.state) == [:incus_access]
      AccessProgram.change(ctx.vm, mode: :ready, answer: :given)
      check!(ctx)
      assert report(ctx).revision > before.revision
      assert AccessProgram.covered(ctx.vm) == ["agents"]
      assert Incus.Access.missing(ctx.state) == []
    end

    test "a newly named project waits without interrupting an earlier one", ctx do
      AccessProgram.change(ctx.vm, answer: :dropped)
      names = ["agents", "builds", "more"]
      assert {:ok, ^names} = run(ctx, fn -> Projects.set(ctx.uid, names) end)
      check!(ctx)
      assert Incus.Access.missing(ctx.state) == [:incus_access]
      expected = %{"agents" => "working", "builds" => "working", "more" => "waiting"}
      assert reach(ctx) == expected

      # The VM cannot add a project to the earlier signed list by naming it.
      AccessProgram.change(ctx.vm, mode: %{report(ctx) | projects: names})
      assert reach(ctx) == expected
      assert Incus.Access.missing(ctx.state) == [:incus_access]
    end

    test "a project that Macus still opens is covered only by the list that has it", ctx do
      run(ctx, fn ->
        {:ok, _token, client} = Agents.add(ctx.uid, "claude", true)
        {:ok, _, _} = Agents.complete(ctx.uid, "claude", client.bearer_token.token_id)
      end)

      address = %Macus.Access.Source{kind: :repository, address: "github.com/upmaru/macus"}

      {:ok, project} =
        run(ctx, fn -> Projects.open(ctx.uid, address, "macus", "agent:claude") end)

      # Nothing is there yet, so nothing else waits for it.
      check!(ctx)
      assert Incus.Access.missing(ctx.state) == []
      assert covered(ctx) == ["agents", "builds"]
      {:ok, _} = run(ctx, fn -> Projects.made(project.id) end)
      assert Incus.Access.missing(ctx.state) == [:incus_access]

      # The VM cannot add it to the earlier list by naming it, and a new list that the VM
      # does not take is none.
      before = report(ctx)
      AccessProgram.change(ctx.vm, mode: %{before | projects: before.projects ++ ["macus"]})
      assert "macus" not in covered(ctx)
      AccessProgram.change(ctx.vm, mode: :ready, answer: :dropped)
      check!(ctx)
      assert "macus" not in covered(ctx)
      # Nor can it now that the new list is on its way.
      AccessProgram.change(ctx.vm, mode: %{before | projects: before.projects ++ ["macus"]})
      assert "macus" not in covered(ctx)
      AccessProgram.change(ctx.vm, mode: :ready)
      AccessProgram.change(ctx.vm, answer: :given, skip: %{"macus" => "missing"})
      check!(ctx)
      assert "macus" not in covered(ctx)
      AccessProgram.change(ctx.vm, skip: %{})
      check!(ctx)
      assert covered(ctx) == ["agents", "builds", "macus"]
      assert Incus.Access.missing(ctx.state) == []

      # Also not after another start of the VM, and not without an answer.
      AccessProgram.restart(ctx.vm)
      assert covered(ctx) == []
      check!(ctx)
      assert "macus" in covered(ctx)
      AccessProgram.change(ctx.vm, runtime: "stopped")
      assert covered(ctx) == []
    end

    test "a project that Macus still opens and the certificate does not cover is a problem",
         ctx do
      {:ok, []} = run(ctx, fn -> Projects.set(ctx.uid, []) end)
      check!(ctx)
      project = opening!(ctx, "macus")

      # The VM leaves it out at the step `made`.
      for {reason, text} <- [
            {"missing", "there is no such project in Incus"},
            {"unrestricted", "it is not restricted"},
            {"SECRET", "a reason that this version of Macus does not know"}
          ] do
        AccessProgram.change(ctx.vm, skip: %{"macus" => reason})
        check!(ctx)
        code = if reason == "SECRET", do: "project_other", else: "project_" <> reason
        problem = uncovered!(ctx, code, "refused")
        assert problem["message"] =~ text
        assert problem["message"] =~ "macus mcp project close macus"
        refute inspect(access(ctx)) =~ "SECRET"
      end

      # Nothing else is wrong once the certificate covers it.
      AccessProgram.change(ctx.vm, skip: %{})
      assert covered(ctx) == ["macus"]
      assert %{"problems" => [], "notes" => [], "projects" => []} = access(ctx)
      {:ok, _} = run(ctx, fn -> Projects.covered(project.id) end)
      assert %{"problems" => [], "notes" => []} = access(ctx)
      assert reach(ctx, ["macus"]) == %{"macus" => "working"}

      # The VM starts again at the step `covered`, and has no list.
      AccessProgram.restart(ctx.vm)
      uncovered!(ctx, "project_opening", "waiting")
      # It has one, but leaves the project out now.
      AccessProgram.change(ctx.vm, skip: %{"macus" => "missing"})
      check!(ctx)
      uncovered!(ctx, "project_missing", "refused")
      # It names the project twice.
      AccessProgram.change(ctx.vm, mode: %{report(ctx) | projects: ["macus"]})
      uncovered!(ctx, "project_missing", "refused")
      # There is no answer.
      AccessProgram.change(ctx.vm, mode: 503)
      problem = uncovered!(ctx, "project_not_known", "unknown")
      assert problem["message"] =~ "It is not known whether exOS can use this project."

      AccessProgram.change(ctx.vm, mode: :ready, runtime: "stopped")
      assert %{"state" => "off", "problems" => [], "notes" => []} = access(ctx)
      assert reach(ctx, ["macus"]) == %{"macus" => "unknown"}
    end

    test "a project that Macus still opens waits for a list that has not arrived", ctx do
      AccessProgram.change(ctx.vm, answer: :dropped)
      opening!(ctx, "macus")
      check!(ctx)
      assert %{"state" => "ready", "projects" => ["agents", "builds"]} = shown = access(ctx)

      assert [%{"code" => "project_opening", "project" => "macus", "message" => text}] =
               shown["problems"]

      assert text =~ "Macus is still opening macus. exOS cannot use this project yet."
      assert [%{"message" => "exOS can use Incus in: agents, builds."}] = shown["notes"]
      assert %{"macus" => "waiting", "agents" => "working"} = reach(ctx, ["agents", "macus"])

      # The VM cannot add it to the earlier list by naming it.
      report = report(ctx)
      AccessProgram.change(ctx.vm, mode: %{report | projects: report.projects ++ ["macus"]})
      assert ["project_opening"] = codes(access(ctx))
      assert %{"macus" => "waiting"} = reach(ctx, ["macus"])
    end

    test "a project counts as covered only by the last list, as an earlier one can arrive late",
         ctx do
      assert covered(ctx) == ["agents", "builds"]
      AccessProgram.change(ctx.vm, answer: :dropped)

      for names <- [["agents"], ["agents", "builds"]] do
        {:ok, ^names} = run(ctx, fn -> Projects.set(ctx.uid, names) end)
        check!(ctx)
        # The VM still has the first one, with both.
        assert AccessProgram.covered(ctx.vm) == ["agents", "builds"]
        assert covered(ctx) == []
      end

      AccessProgram.change(ctx.vm, answer: :given)
      check!(ctx)
      assert covered(ctx) == ["agents", "builds"]
    end

    test "no all-clear while the earlier list still grants the last project", ctx do
      AccessProgram.change(ctx.vm, answer: :dropped)
      assert {:ok, []} = run(ctx, fn -> Projects.set(ctx.uid, []) end)
      check!(ctx)
      assert AccessProgram.covered(ctx.vm) == ["agents", "builds"]
      assert %{"projects" => [], "notes" => []} = access(ctx)
      assert Incus.Access.missing(ctx.state) == [:incus_access]
    end

    test "no name, reason or field that only the VM knows", ctx do
      report =
        Map.merge(report(ctx), %{
          projects: ["agents", "SECRET"],
          skipped: [%{project: "SECRET", reason: "missing"}],
          certificate: %{fingerprint: "SECRET", generation: 1, not_after: 2_113_862_400_000},
          field: "SECRET"
        })

      AccessProgram.change(ctx.vm, mode: report)
      assert %{"projects" => ["agents"], "skipped" => [], "certificate" => nil} = access(ctx)
      refute inspect(access(ctx)) =~ "SECRET"

      for value <- [%{projects: 1, skipped: "x", corrected: 7}, %{certificate: "x"}] do
        AccessProgram.change(ctx.vm, mode: Map.merge(report(ctx), value))
        assert %{"state" => "ready", "problems" => []} = access(ctx)
      end
    end

    test "waiting and no answer only after a minute", ctx do
      for {mode, word, text} <- [
            {%{state: "waiting", start: report(ctx).start}, "waiting",
             "Macus has not sent your list"},
            {%{state: "unavailable"}, "unavailable", "its program in the VM does not answer"},
            {%{state: "unknown"}, "unavailable", "its program in the VM does not answer"},
            {503, "unavailable", "its program in the VM does not answer"}
          ] do
        AccessProgram.change(ctx.vm, mode: mode, answer: 503)
        check!(ctx)
        assert %{"state" => ^word, "problems" => []} = access(ctx)

        # A word that stays keeps its time through the next checks.
        later!(ctx, 59)
        check!(ctx)
        assert %{"problems" => []} = access(ctx)
        later!(ctx, 2)
        check!(ctx)
        assert [%{"code" => ^word, "message" => message}] = access(ctx)["problems"]
        assert message =~ text

        # The present report counts, not that of the last check.
        AccessProgram.change(ctx.vm, mode: :ready, answer: :given)
        assert %{"state" => "ready", "problems" => []} = access(ctx)
        check!(ctx)
      end
    end

    test "an appliance without the program, and nothing while the runtime is off", ctx do
      AccessProgram.change(ctx.vm, mode: %{state: "absent"})
      assert %{"state" => "absent", "problems" => [problem], "notes" => []} = access(ctx)
      assert problem["message"] =~ "does not let exOS use Incus. Run macus runtime upgrade."

      AccessProgram.change(ctx.vm, mode: :ready, runtime: "stopped")
      check!(ctx)
      later!(ctx, 3_600)

      assert %{"state" => "off", "problems" => [], "notes" => [], "projects" => []} =
               access(ctx)
    end

    test "only an explicitly stopped runtime is off", ctx do
      for state <- [nil, "starting", "stopping", "absent", "failed", "unknown", "future", 42] do
        AccessProgram.change(ctx.vm, runtime: state)
        assert %{"state" => "unavailable"} = access(ctx)
        assert {:ok, %{replaced: false, off: false}} = change(ctx, 0)
      end
    end

    test "a change by hand that was put back", ctx do
      at = DateTime.to_unix(~U[2026-11-03 10:00:00Z], :millisecond)
      AccessProgram.change(ctx.vm, corrected: %{at: at, kind: "SECRET"})
      check!(ctx)
      assert %{"problems" => [problem], "projects" => ["agents", "builds"]} = access(ctx)
      assert problem["code"] == "corrected"

      assert problem["message"] ==
               "Somebody changed the rights of exOS in Incus on 2026-11-03. They are back to your list."

      # The record of the list has both.
      events =
        run(ctx, fn ->
          Repo.all(from e in Event.of(ProjectList), order_by: e.id, select: e.name)
        end)

      assert events == ["send", "confirm", "alter", "confirm"]
    end

    test "a new certificate that nobody asked for", ctx do
      certificate = AccessProgram.certificate("other", 1)
      AccessProgram.change(ctx.vm, certificate: certificate)
      check!(ctx)
      today = Date.to_iso8601(Date.utc_today())
      assert %{"problems" => [], "notes" => [_, note]} = access(ctx)
      assert note["code"] == "new_certificate"
      assert note["message"] =~ "since #{today}, because the old one was missing."

      # It is no news for ever.
      run(ctx, fn ->
        Repo.query!("DROP TRIGGER events_no_update")
        past = DateTime.add(DateTime.utc_now(), -31, :day)
        Repo.update_all(Event.of(ExOSCertificate), set: [inserted_at: past])
      end)

      assert %{"notes" => [%{"code" => "ready"}]} = access(ctx)
    end

    test "near its end the date and the command", ctx do
      for {days, codes} <- [{91, []}, {89, ["expires_soon"]}, {-1, ["expires_soon"]}] do
        ends = DateTime.add(DateTime.utc_now(), days, :day)
        AccessProgram.change(ctx.vm, not_after: DateTime.to_unix(ends, :millisecond))
        shown = access(ctx)
        assert codes(shown) == codes

        for %{"message" => text} <- shown["problems"] do
          assert text =~ "ends on #{Date.to_iso8601(DateTime.to_date(ends))}."
          assert text =~ "Run macus exos incus-certificate replace."
        end
      end

      # Said once: the reason for the refusal has it already.
      AccessProgram.change(ctx.vm,
        mode: Map.merge(report(ctx), %{state: "refused", reason: "not_valid"})
      )

      assert codes(access(ctx)) == ["not_valid"]
    end
  end

  test "nothing is shown or replaced on a Macus that gives exOS no access", ctx do
    assert control(ctx, "GET", "/control/exos-incus-access") == {200, %{"access" => nil}}
    assert {409, %{"error" => %{"message" => message}}} = replace(ctx)
    assert message =~ "does not let exOS use Incus yet" and message =~ "Nothing was changed"
    assert Incus.Access.missing(ctx.state) == [:incus_connection]
    assert requests(ctx) == []
    assert records(ctx) == [0, 0, 0]
  end

  for {host_check, runtime} <- [{false, "ready"}, {true, "stopped"}] do
    test "a #{runtime} reply cannot authorize a replacement after delivery restarts", ctx do
      AccessProgram.change(ctx.vm, runtime: unquote(runtime))
      opts = [compares_host: unquote(host_check)]
      deliver!(ctx, 3_600_000, opts)
      check!(ctx)
      before = records(ctx)

      # Hold the answer across a real process restart at the same socket.
      caller = self()
      handler = :sys.get_state(ctx.daemon).handler

      :sys.replace_state(ctx.daemon, fn daemon ->
        blocked = fn request ->
          response = handler.(request)
          send(caller, {:reply_ready, self()})

          receive do
            :release -> response
          after
            3_000 -> flunk("the fixture did not release the answer")
          end
        end

        %{daemon | handler: blocked}
      end)

      replacing = Task.async(fn -> change(ctx, 0) end)
      assert_receive {:reply_ready, worker}, 2_000
      :sys.replace_state(ctx.daemon, &%{&1 | handler: handler})
      :ok = stop_supervised(Incus.Access.Delivery)
      deliver!(ctx, 3_600_000, opts)
      send(worker, :release)

      assert Task.await(replacing) == {:error, :host_unverified}
      assert records(ctx) == before
    end
  end

  test "the direct route shows the same clients without asking for a certificate", ctx do
    path = "/control/agent-clients"
    params = %{"name" => "codex", "allow_changes" => false}
    assert {201, _} = control(ctx, "POST", path, params)

    assert {200, %{"clients" => [client], "workload_route" => "direct"}} =
             before = control(ctx, "GET", path)

    refute Map.has_key?(client, "project_access")

    :ok = delivered(ctx)
    AccessProgram.change(ctx.vm, mode: 503)
    reads = requests(ctx)
    assert control(ctx, "GET", path) == before
    assert requests(ctx) == reads
  end

  test "the control socket refuses replacement until the host has been checked", ctx do
    deliver!(ctx, 3_600_000, compares_host: true)
    assert {409, %{"error" => %{"message" => message}}} = replace(ctx)
    assert message =~ "has not verified the host"
    assert records(ctx) == [0, 0, 0]
    assert AccessProgram.get(ctx.vm, :reads) == 0
  end

  describe "replacing the exOS certificate" do
    setup :delivered

    test "owner replaces it", ctx do
      assert replace(ctx) == {200, %{"replaced" => true, "runtime_off" => false}}
      assert AccessProgram.named(ctx.vm) == "made-2"
      assert AccessProgram.covered(ctx.vm) == ["agents", "builds"]

      assert certificates(ctx) == [{"made-1", "replaced"}, {"made-2", "current"}]
      assert %{"replacement_outstanding" => false, "problems" => []} = shown = access(ctx)
      # The owner knows it, so it is no news.
      assert [%{"code" => "ready"}] = shown["notes"]

      owner = Macus.Auth.owner_key(ctx.uid)
      assert {"replace", owner} in events(ctx)

      assert List.last(AccessProgram.sent(ctx.vm))["revoked"] == [
               AccessProgram.fingerprint("made-1")
             ]
    end

    test "not confirmed", ctx do
      before = {records(ctx), length(AccessProgram.sent(ctx.vm))}

      for body <- [%{}, %{"confirm" => false}, %{"confirm" => "true"}, %{"confirm" => 1}] do
        assert {400, %{"error" => %{"message" => text}}} = replace(ctx, body)
        assert text =~ "Nothing was changed"
      end

      assert {records(ctx), length(AccessProgram.sent(ctx.vm))} == before
      assert AccessProgram.named(ctx.vm) == "made-1"
    end

    test "server stops in between", ctx do
      # The VM takes the list, and the server is gone before it learns of that.
      AccessProgram.change(ctx.vm, answer: :lost)
      :ok = stop_supervised(Incus.Access.Delivery)
      deliver!(ctx, 3_600_000)
      check!(ctx)
      assert {:ok, %{replaced: false}} = change(ctx, 0)
      eventually(fn -> AccessProgram.named(ctx.vm) == "made-2" end)
      :ok = stop_supervised(Incus.Access.Delivery)
      AccessProgram.change(ctx.vm, answer: :given)
      assert certificates(ctx) == [{"made-1", "replacing"}]

      deliver!(ctx, 3_600_000)
      check!(ctx)
      assert certificates(ctx) == [{"made-1", "replaced"}, {"made-2", "current"}]
      assert AccessProgram.named(ctx.vm) == "made-2"
      generations = Enum.map(AccessProgram.sent(ctx.vm), & &1["generation"])
      assert Enum.uniq(generations) == [1, 2]
    end

    test "runtime is off", ctx do
      AccessProgram.change(ctx.vm, runtime: "stopped")
      assert replace(ctx) == {200, %{"replaced" => false, "runtime_off" => true}}
      # A second call changes nothing.
      before = records(ctx)
      assert replace(ctx) == {200, %{"replaced" => false, "runtime_off" => true}}
      assert records(ctx) == before
      assert %{"state" => "off", "problems" => [problem]} = access(ctx)
      assert problem["code"] == "replacement_outstanding"
      assert problem["message"] =~ "after the next start of the runtime"

      AccessProgram.restart(ctx.vm)
      AccessProgram.change(ctx.vm, runtime: "ready")
      check!(ctx)
      assert AccessProgram.named(ctx.vm) == "made-2"
      assert access(ctx)["problems"] == []
    end

    test "says that it is outstanding while the VM has not named another one", ctx do
      AccessProgram.change(ctx.vm, answer: 503)
      assert {:ok, %{replaced: false, off: false}} = change(ctx, 300)
      assert [problem] = access(ctx)["problems"]
      assert problem["code"] == "replacement_outstanding" and problem["message"] =~ "keeps trying"

      assert run(ctx, fn -> Incus.Access.replace(ctx.state, ctx.uid, false) end) ==
               {:error, :certificate_not_confirmed}

      AccessProgram.change(ctx.vm, answer: :given)
      assert {:ok, %{replaced: true}} = change(ctx, 10_000)
      assert AccessProgram.named(ctx.vm) == "made-2"
    end

    test "a revocation from before the certificate returned does not end a replacement", ctx do
      # Losing the first certificate revokes it, but a backup can restore it.
      for name <- ["other", "made-1"] do
        AccessProgram.change(ctx.vm, certificate: AccessProgram.certificate(name, 1))
        check!(ctx)
        assert access(ctx)["replacement_outstanding"] == false
      end

      AccessProgram.change(ctx.vm, stalled: ["agents", "builds"])
      assert {:ok, %{replaced: false}} = change(ctx, 1_000)
      assert AccessProgram.named(ctx.vm) == "made-2"
      assert access(ctx)["replacement_outstanding"]

      :ok = stop_supervised(Incus.Access.Delivery)
      deliver!(ctx, 3_600_000)
      check!(ctx)
      before = records(ctx)
      assert {:ok, %{replaced: false}} = change(ctx, 100)
      assert records(ctx) == before

      AccessProgram.change(ctx.vm, stalled: nil)
      assert {:ok, %{replaced: true}} = change(ctx, 10_000)
      assert AccessProgram.named(ctx.vm) == "made-2"
      refute access(ctx)["replacement_outstanding"]
    end

    # exOS names the new certificate before Incus has removed the old one.
    test "is outstanding as long as Incus can still have the old one", ctx do
      AccessProgram.change(ctx.vm, stalled: ["agents", "builds"])
      assert {:ok, %{replaced: false, off: false}} = change(ctx, 1_000)
      assert certificates(ctx) == [{"made-1", "replaced"}, {"made-2", "current"}]

      assert %{"replacement_outstanding" => true, "problems" => problems} = access(ctx)

      assert %{"message" => message} =
               Enum.find(problems, &(&1["code"] == "replacement_outstanding"))

      assert message =~ "Incus can still have the old certificate of exOS. Macus keeps trying"

      AccessProgram.change(ctx.vm, runtime: "stopped")
      assert [%{"message" => message}] = access(ctx)["problems"]
      assert message =~ "It is removed after the next start of the runtime."
      AccessProgram.change(ctx.vm, runtime: "ready")

      # A second call does not replace the new one.
      before = records(ctx)
      assert {:ok, %{replaced: false}} = change(ctx, 100)
      assert records(ctx) == before

      AccessProgram.change(ctx.vm, stalled: nil)
      assert {:ok, %{replaced: true}} = change(ctx, 10_000)
      assert AccessProgram.named(ctx.vm) == "made-2"
      assert %{"replacement_outstanding" => false, "problems" => []} = access(ctx)
    end

    # exOS keeps the reason of the list before until Incus has answered. With these
    # two the old certificate still has its projects.
    for reason <- ["listener_unavailable", "listener_conflict"] do
      test "is outstanding while the VM still reports #{reason}", ctx do
        AccessProgram.change(ctx.vm, stalled: ["agents", "builds"], stale: unquote(reason))
        assert {:ok, %{replaced: false, off: false}} = change(ctx, 1_000)
        assert %{"replacement_outstanding" => true} = access(ctx)

        AccessProgram.change(ctx.vm, stalled: nil)
        assert {:ok, %{replaced: true}} = change(ctx, 10_000)
        assert AccessProgram.named(ctx.vm) == "made-2"
      end
    end

    test "is refused where the appliance has no program for it", ctx do
      before = records(ctx)
      AccessProgram.change(ctx.vm, mode: %{state: "absent"})
      assert {409, %{"error" => %{"message" => text}}} = replace(ctx)
      assert text =~ "Run macus runtime upgrade"
      assert records(ctx) == before
    end

    # The VM made the new certificate, and its files were damaged before Macus saw it.
    test "a new one that is damaged before Macus saw it", ctx do
      AccessProgram.change(ctx.vm, answer: :lost)
      assert {:ok, %{replaced: false}} = change(ctx, 0)
      eventually(fn -> AccessProgram.named(ctx.vm) == "made-2" end)
      AccessProgram.change(ctx.vm, damaged: [2], answer: :given)

      # Without the owner nothing ends that, also not after a start of the VM.
      for _ <- 1..3, do: check!(ctx)
      AccessProgram.restart(ctx.vm)
      for _ <- 1..3, do: check!(ctx)
      assert %{"state" => "refused", "problems" => [damaged, outstanding]} = access(ctx)
      assert damaged["message"] =~ "Run macus exos incus-certificate replace."
      assert outstanding["code"] == "replacement_outstanding"
      assert AccessProgram.covered(ctx.vm) == []

      assert replace(ctx) == {200, %{"replaced" => true, "runtime_off" => false}}
      assert AccessProgram.named(ctx.vm) == "made-3"
      assert AccessProgram.covered(ctx.vm) == ["agents", "builds"]
      assert certificates(ctx) == [{"made-1", "replaced"}, {"made-3", "current"}]
      assert %{"state" => "ready", "problems" => []} = access(ctx)

      owner = Macus.Auth.owner_key(ctx.uid)

      assert replacements(ctx) == [
               {"ask", owner},
               {"send", "system:macus"},
               {"confirm", "system:macus"}
             ]
    end
  end

  test "damaged files and a new store", ctx do
    AccessProgram.change(ctx.vm, damaged: [4])
    deliver!(ctx, 3_600_000)
    check!(ctx)
    assert codes(access(ctx)) == ["state_damaged"]
    now = System.os_time(:second)
    assert replace(ctx) == {200, %{"replaced" => true, "runtime_off" => false}}
    assert %{generation: generation} = AccessProgram.get(ctx.vm, :certificate)
    assert generation >= now
    assert AccessProgram.covered(ctx.vm) == ["agents", "builds"]
    assert [{"ask", _}, {"send", _}, {"confirm", _}] = replacements(ctx)
  end

  test "an agent can only do what the policy and the certificate both allow", ctx do
    deliver!(ctx, 3_600_000)
    check!(ctx)

    # What the policy says about agents, what the certificate covers, and what is shown.
    for {policy, skip, answer, shown} <- [
          {"working", %{}, :given, "working"},
          {"waiting", %{}, :given, "waiting"},
          {"refused", %{}, :given, "refused"},
          {"unknown", %{}, :given, "unknown"},
          {"waiting", %{"agents" => "missing"}, :given, "refused"},
          {"unknown", %{"agents" => "missing"}, :given, "refused"},
          {"working", %{}, :dropped, "waiting"},
          {"refused", %{}, :dropped, "refused"},
          {"unknown", %{}, :dropped, "unknown"}
        ] do
      AccessProgram.change(ctx.vm, skip: skip, answer: answer)
      if answer == :dropped, do: AccessProgram.restart(ctx.vm)
      view = %{answers: true, reach: fn "p", "look" -> %{"agents" => policy} end}
      limited = run(ctx, fn -> Incus.Access.limit(view, ctx.state) end)
      assert limited.answers and limited.reach.("p", "look") == %{"agents" => shown}
    end
  end

  test "a project of which Macus knows no coverage never works", ctx do
    deliver!(ctx, 3_600_000)
    check!(ctx)
    assert reach(ctx, ["agents", "other"]) == %{"agents" => "working", "other" => "unknown"}
  end

  # A project that Macus has made and still opens.
  defp opening!(ctx, name) do
    run(ctx, fn ->
      {:ok, _token, client} = Agents.add(ctx.uid, "claude", true)
      {:ok, _, _} = Agents.complete(ctx.uid, "claude", client.bearer_token.token_id)
      address = %Macus.Access.Source{kind: :repository, address: "example.com/fixture/" <> name}
      {:ok, project} = Projects.open(ctx.uid, address, name, "agent:claude")
      {:ok, project} = Projects.made(project.id)
      project
    end)
  end

  # The project `macus` is the one problem, and nothing says that it works.
  defp uncovered!(ctx, code, reach) do
    shown = access(ctx)
    assert shown["projects"] == [] and shown["notes"] == []
    assert [%{"code" => ^code, "project" => "macus"} = problem] = shown["problems"]
    assert reach(ctx, ["macus"]) == %{"macus" => reach}
    assert covered(ctx) == []
    assert Incus.Access.missing(ctx.state) == [:incus_access]
    problem
  end

  defp reach(ctx, names \\ nil) do
    run(ctx, fn ->
      working = Map.new(names || Projects.list(), &{&1, "working"})
      view = %{answers: true, reach: fn "p", "look" -> working end}
      Incus.Access.limit(view, ctx.state).reach.("p", "look")
    end)
  end

  defp delivered(ctx) do
    deliver!(ctx, 3_600_000)
    check!(ctx)
    assert AccessProgram.covered(ctx.vm) == ["agents", "builds"]
    :ok
  end

  defp deliver!(ctx, interval, extra \\ []) do
    {:ok, client} = Macus.Runtime.Client.new(ctx.state, ctx.uid)
    seed = {__MODULE__, :seed, [ctx.key]}
    opts = [state: ctx.state, client: client, seed: seed, interval_ms: interval]
    start_supervised!({Incus.Access.Delivery, opts ++ extra})
  end

  # One more comparison with the VM, which has ended.
  defp check!(ctx) do
    Incus.Access.Delivery.kick(ctx.state)
    :sys.get_state(delivery(ctx))
  end

  defp delivery(ctx) do
    key = {Incus.Access.Delivery, Configuration.gateway_dir(ctx.state)}
    [{pid, _}] = Registry.lookup(Store.registry(), key)
    pid
  end

  # As if what the process saw had been so for this many seconds longer.
  defp later!(ctx, seconds) do
    key = {Incus.Access.Delivery, Configuration.gateway_dir(ctx.state)}

    :sys.replace_state(delivery(ctx), fn state ->
      Registry.update_value(Store.registry(), key, fn
        %{seen: {word, since}} = value -> %{value | seen: {word, since - seconds * 1_000}}
        value -> value
      end)

      state
    end)
  end

  # What the VM reports now, with atoms.
  defp report(ctx) do
    mode = AccessProgram.get(ctx.vm, :mode)
    AccessProgram.change(ctx.vm, mode: :ready)
    request = %{method: "GET", target: "/exos/incus-access"}
    %{body: report} = AccessProgram.answer(ctx.vm, request)
    AccessProgram.change(ctx.vm, mode: mode)
    report
  end

  defp covered(ctx), do: run(ctx, fn -> Incus.Access.covered(ctx.state) end)

  defp access(ctx) do
    {200, %{"access" => access}} = control(ctx, "GET", "/control/exos-incus-access")
    access
  end

  defp codes(shown), do: Enum.map(shown["problems"], & &1["code"])

  defp replace(ctx, body \\ %{"confirm" => true}),
    do: control(ctx, "POST", "/control/exos-incus-certificate/replace", body)

  defp change(ctx, wait_ms) do
    run(ctx, fn -> Incus.Access.replace(ctx.state, ctx.uid, true, wait_ms: wait_ms) end)
  end

  defp certificates(ctx) do
    names = Map.new(["made-1", "made-2", "made-3"], &{AccessProgram.fingerprint(&1), &1})

    run(ctx, fn ->
      for c <- Repo.all(from c in ExOSCertificate, order_by: c.id),
          do: {names[c.fingerprint], c.current_state}
    end)
  end

  defp events(ctx), do: events(ctx, ExOSCertificate)
  defp replacements(ctx), do: events(ctx, ExOSReplacement)

  defp events(ctx, schema) do
    run(ctx, fn ->
      Repo.all(
        from e in Event.of(schema),
          join: a in assoc(e, :actor),
          order_by: e.id,
          select: {e.name, a.key}
      )
    end)
  end

  defp records(ctx) do
    run(ctx, fn ->
      for schema <- [ProjectList, ExOSCertificate, ExOSReplacement],
          do: Repo.aggregate(Event.of(schema), :count)
    end)
  end

  defp requests(ctx), do: HTTPFixture.requests(ctx.daemon)
  defp run(ctx, fun), do: Store.run(ctx.state, fun)

  defp control(ctx, method, path, body \\ nil) do
    {:ok, socket} =
      :gen_tcp.connect({:local, Macus.Control.path(ctx.state)}, 0, [:binary, active: false])

    body = if body, do: Jason.encode!(body), else: ""

    :ok =
      :gen_tcp.send(socket, [
        "#{method} #{path} HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n",
        "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n\r\n",
        body
      ])

    ["HTTP/1.1 " <> <<status::binary-size(3)>> <> _, answer] =
      socket |> received("") |> String.split("\r\n\r\n", parts: 2)

    {String.to_integer(status), Jason.decode!(answer)}
  end

  defp received(socket, read) do
    case :gen_tcp.recv(socket, 0, 90_000) do
      {:ok, data} -> received(socket, read <> data)
      {:error, :closed} -> read
    end
  end

  defp eventually(check, left \\ 500) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("it did not happen")
      true -> Process.sleep(10) && eventually(check, left - 1)
    end
  end
end
