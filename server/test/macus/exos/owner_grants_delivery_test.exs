defmodule Macus.ExOS.OwnerGrantsDeliveryTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Access.{Agents, Grant, Grants, Projects}
  alias Macus.Control.Router
  alias Macus.ExOS.{Client, Key, Owner, OwnerGrants, OwnerGrantsDelivery, Permitted, Policy}

  alias Macus.Store.{
    BearerTokens,
    Event,
    ExOSBaseline,
    Expiry,
    Governed,
    OwnerGrant,
    WorkloadRoutes
  }

  alias Macus.TestSupport.{ExOSPolicy, ExOSRouter, StoreFixtures}

  @reads ~w(incus_instance_get incus_instance_list incus_instance_state_get)
  @create "incus_instance_create"

  setup do
    root = Path.join(System.tmp_dir!(), "mxg-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    store = StoreFixtures.start!(state, uid)
    StoreFixtures.projects!(state, uid)
    {:ok, key} = Key.create(state, uid)

    {:ok, client} =
      Client.new(state, uid,
        key: key,
        gateway: "macus",
        audience: "vz",
        target: "vz-1",
        domain: "macus.internal"
      )

    seed = %{
      "version" => 1,
      "host_id" => "vz",
      "domain" => "macus.internal",
      "targets" => ["vz", "vz-1"],
      "gateways" => [%{"id" => "macus", "keys" => [Key.seed_entry(key)]}]
    }

    policy = start_supervised!({ExOSPolicy, []})
    ctx = %{state: state, uid: uid, store: store, client: client, seed: seed, policy: policy}
    up!(ctx)
    # It checks once by itself when it starts. A test begins after that, or the
    # check could fall between any two of its steps.
    ctx |> access!() |> :sys.get_state()
    ctx
  end

  def client(client), do: {:ok, client}

  test "each owner view signs only its own scopes for this target", ctx do
    id = "019b4a5e-0000-7000-8000-000000000001"

    item = %{
      "sequence" => 42,
      "status" => "pending",
      "execution_id" => id,
      "approval_id" => id,
      "step_id" => "1",
      "operation_id" => @create,
      "contract_version" => "1",
      "expires_at" => System.os_time(:millisecond) + 120_000,
      "plan_sha256" => String.duplicate("a", 64)
    }

    conn = Plug.Test.conn(:get, "/control") |> Plug.Conn.put_private(:macus_store, ctx.store)
    view = ["approvals.decide", "journal.read"]

    routes = [
      {:executions, "GET", "/executions", view},
      {:activity, "GET", "/activity", view},
      {:journal, "GET", "/journal", ["journal.read"]},
      {{:preview, item}, "GET", "/journal/42/content", ["approvals.decide"]},
      {{:decision, item}, "POST", "/executions/#{id}/approvals", ["approvals.decide"]}
    ]

    for bad <- [
          Plug.Test.conn(:get, "/control"),
          %{conn | path_info: ["mcp"]},
          %{conn | path_info: ["live"]},
          %{conn | req_headers: [{"Authorization", "Bearer example"}]},
          Plug.Conn.put_private(conn, :macus_store, %{ctx.store | uid: ctx.uid + 1})
        ] do
      for {action, method, _, _} <- routes do
        assert {:error, :not_permitted} ==
                 Owner.prepare(%{bad | method: method}, ctx.client, action)
      end

      assert {:error, :not_permitted} == Owner.join(bad, ctx.client)
    end

    for action <- [
          :policy,
          :checkpoint,
          "/executions",
          {:preview, %{item | "status" => "approved"}},
          {:decision, item}
        ] do
      assert {:error, :not_permitted} == Owner.prepare(conn, ctx.client, action)
    end

    other = %{ctx.client | socket: ctx.client.socket <> ".other"}
    assert {:error, :not_permitted} == Owner.prepare(conn, other, :executions)
    assert {:error, :not_permitted} == Owner.join(conn, other)

    wrong = {:decision, %{item | "execution_id" => "../journal"}}
    assert {:error, :not_permitted} == Owner.prepare(%{conn | method: "POST"}, ctx.client, wrong)
    assert requests(ctx) == []

    for {action, method, path, scopes} <- routes do
      assert {:ok, caller, request} = Owner.prepare(%{conn | method: method}, ctx.client, action)
      # Fixture checks the assertion, without submitting any decision.
      assert {:ok, _} = Client.request(ctx.client, caller, request)
      claims = List.last(requests(ctx)).claims
      assert claims["principal"] == "macus:owner"
      assert claims["target"] == "vz-1"
      assert claims["api_version"] == "1"
      assert {claims["method"], claims["path"], claims["scopes"]} == {method, path, scopes}
    end

    assert length(requests(ctx)) == length(routes)
  end

  describe "after the switch" do
    test "each connected agent gets the reads in the agent projects, and no more", ctx do
      add!(ctx, "look", false)
      add!(ctx, "change", true)
      run(ctx, fn -> {:ok, _, _} = BearerTokens.issue(ctx.uid, "ci", ["incus.read"]) end)
      settled!(ctx)
      assert requests(ctx) == []

      switch!(ctx, "exos")
      settled!(ctx)

      for name <- ["look", "change"], do: assert(allowed(ctx, name) == reads())
      assert ExOSPolicy.allowed(ctx.policy, "ci") == []
      assert [_, _] = ExOSPolicy.document(ctx.policy)["grants"]
    end

    test "changes are allowed for the one of two agents the owner agrees to", ctx do
      {old, _} = add!(ctx, "claude", true)
      {other, _} = add!(ctx, "codex", true)
      switch!(ctx, "exos")
      settled!(ctx)
      before = entries(ctx, "codex")

      {new, client} = add!(ctx, "claude", true)
      assert client.bearer_token.scopes == ["runtime.read", "incus.read", "incus.write"]
      assert Enum.map([old, new, other], &access(ctx, &1)) == [:look_only, :changes, :look_only]
      assert allowed(ctx, "claude") == Enum.sort([{@create, "agents"} | reads()])
      assert entries(ctx, "codex") == before

      # The one new entry is the baseline's, for this agent, project and operation.
      [bound] = for %{"id" => "containers"} = grant <- ExOSPolicy.baseline()["grants"], do: grant
      [entry] = for %{"id" => "macus:changes:" <> _} = grant <- entries(ctx, "claude"), do: grant

      assert entry ==
               bound
               |> Map.delete("new_principals")
               |> Map.merge(%{
                 "id" => "macus:changes:claude:1",
                 "principals" => ["agent:claude"],
                 "operations" => [@create],
                 "namespaces" => ["agents"],
                 "approval" => "always"
               })
    end

    test "the owner keeps the view of this target after the last agent leaves", ctx do
      switch!(ctx, "exos")
      add!(ctx, "claude", true)
      settled!(ctx)
      initial = ExOSPolicy.document(ctx.policy)
      owner = %{"principals" => ["macus:owner"], "targets" => ["vz-1"]}
      approver = Map.merge(owner, %{"operations" => [@create], "namespaces" => ["agents"]})
      assert initial["approvers"] == [approver]
      assert initial["operator_readers"] == [owner]

      remove!(ctx, "claude")
      settled!(ctx)
      final = ExOSPolicy.document(ctx.policy)
      assert final["grants"] == []
      assert final["approvers"] == [approver]
      assert final["operator_readers"] == [owner]
      assert final["revision"] > initial["revision"]
    end

    test "a verification restores only missing owner roles, even without agents", ctx do
      switch!(ctx, "exos")
      :ok = stop_supervised(OwnerGrantsDelivery)
      access!(ctx, verify_ms: 0)
      settled!(ctx)
      assert methods(ctx) == ["GET", "PUT", "GET"]
      initial = ExOSPolicy.document(ctx.policy)
      assert initial["grants"] == []
      assert [%{"namespaces" => ["agents"]}] = initial["approvers"]
      assert [%{"targets" => ["vz-1"]}] = initial["operator_readers"]

      lost = Map.delete(initial, "operator_readers")
      ExOSPolicy.set(ctx.policy, current: lost, used: {lost["revision"], ExOSPolicy.digest(lost)})
      settled!(ctx)
      restored = ExOSPolicy.document(ctx.policy)
      assert Map.delete(restored, "revision") == Map.delete(initial, "revision")
      assert restored["revision"] > initial["revision"]
      settled!(ctx)
      assert ExOSPolicy.document(ctx.policy) == restored
    end

    test "an unmet read does not block repair of the owner's existing policy", ctx do
      switch!(ctx, "exos")
      add!(ctx, "claude", true)
      settled!(ctx)
      initial = ExOSPolicy.document(ctx.policy)

      # Only the existing agent fits. Another one will wait for a different baseline.
      baseline =
        update_in(ExOSPolicy.baseline(), ["grants", Access.at(0)], fn reads ->
          reads |> Map.delete("new_principals") |> Map.put("principals", ["agent:claude"])
        end)

      lost = Map.drop(initial, ["operator_readers", "approvers"])

      ExOSPolicy.set(ctx.policy,
        baseline: baseline,
        current: lost,
        used: {lost["revision"], ExOSPolicy.digest(lost)}
      )

      add!(ctx, "other", false)
      assert reach(ctx, "claude") == %{"agents" => {"working", "waiting"}}
      prior = Enum.count(methods(ctx), &(&1 == "PUT"))

      assert {:error, {:refused, "policy_outside_baseline"}} = settle(ctx)
      repaired = ExOSPolicy.document(ctx.policy)
      assert Map.delete(repaired, "revision") == Map.delete(initial, "revision")
      assert repaired["revision"] > initial["revision"]
      assert reach(ctx, "claude") == %{"agents" => {"working", "working"}}
      assert reach(ctx, "other") == %{"agents" => "refused"}
      assert {"agent:other", "look", "requested"} in states(ctx)
      assert {:error, {:refused, "policy_outside_baseline"}} = settle(ctx)
      assert Enum.count(methods(ctx), &(&1 == "PUT")) == prior + 1
    end

    test "a baseline without the owner's roles gets none, and withdrawals still work", ctx do
      baseline = Map.drop(ExOSPolicy.baseline(), ["approvers", "operator_readers"])
      ExOSPolicy.set(ctx.policy, baseline: baseline)
      switch!(ctx, "exos")
      add!(ctx, "claude", true)
      settled!(ctx)
      assert reach(ctx, "claude") == %{"agents" => {"working", "refused"}}
      assert ExOSPolicy.document(ctx.policy) |> Map.take(["approvers", "operator_readers"]) == %{}
      remove!(ctx, "claude")
      settled!(ctx)
      assert document(ctx) == []
    end

    test "a target reader needs no open project or empty approver selector", ctx do
      baseline = ExOSPolicy.baseline()
      {current, []} = OwnerGrants.with_owner(%{}, baseline, [], ctx.client.target)
      assert current == %{"operator_readers" => baseline["operator_readers"]}

      for section <- ["approvers", "operator_readers"] do
        [entry] = baseline[section]
        full = for n <- 1..256, do: %{entry | "principals" => ["other-#{n}"]}
        original = OwnerGrants.document(%{document: nil}, [], 1, "vz") |> Map.put(section, full)

        {proposed, _own} =
          OwnerGrants.with_owner(original, baseline, ["agents"], ctx.client.target)

        assert {:error, {:not_sent, "policy_selector_limit"}} =
                 Policy.replace(ctx.client, proposed, 5_000)
      end

      assert requests(ctx) == []
    end

    test "removing an agent comes before repairing a full list of readers", ctx do
      switch!(ctx, "exos")
      add!(ctx, "claude", true)
      settled!(ctx)

      names = for n <- 1..256, do: "reader-#{n}"
      [owner] = ExOSPolicy.baseline()["operator_readers"]
      other = %{owner | "principals" => names}
      baseline = %{ExOSPolicy.baseline() | "operator_readers" => [owner, other]}
      readers = for name <- names, do: %{other | "principals" => [name]}
      full = %{ExOSPolicy.document(ctx.policy) | "operator_readers" => readers}

      ExOSPolicy.set(ctx.policy,
        baseline: baseline,
        current: full,
        put: :lost,
        used: {full["revision"], ExOSPolicy.digest(full)}
      )

      before = length(requests(ctx))

      add!(ctx, "other", false)
      remove!(ctx, "claude")
      tokens = token_count(ctx)

      assert {:error, {:agreement, {:not_sent, "policy_selector_limit"}} = failure} =
               add(ctx, "other", true)

      assert Router.describe(failure) ==
               {409, "conflict",
                "Macus could not add this agent's grants. exOS allows at most 256 approver entries and 256 operator reader entries. No token was issued"}

      assert token_count(ctx) == tokens
      assert Enum.drop(methods(ctx), before) == ["GET", "PUT", "GET"]
      reduced = ExOSPolicy.document(ctx.policy)
      assert reduced["revision"] > full["revision"]
      assert reduced == %{full | "revision" => reduced["revision"], "grants" => []}
      assert states(ctx) == [{"agent:other", "look", "requested"}]
      assert [%{current_state: "active", digest: digest} | _] = changes(ctx)
      assert digest == OwnerGrants.digest(reduced)
      assert last_event(ctx, "agent:other", "changes") == {"refuse", "system:macus"}
      records = changes(ctx)
      assert {:error, {:not_sent, "policy_selector_limit"}} = settle(ctx)
      assert changes(ctx) == records
      assert Enum.count(Enum.drop(requests(ctx), before), &(&1.method == "PUT")) == 1
    end

    test "only the owner is signed, with one policy scope for each request", ctx do
      switch!(ctx, "exos")
      add!(ctx, "claude", true)

      for %{claims: claims, method: method} <- requests(ctx) do
        assert claims["principal"] == "macus:owner"
        assert claims["scopes"] == [%{"GET" => "policy.read", "PUT" => "policy.write"}[method]]
        assert claims["api_version"] == "1"
      end

      assert methods(ctx) == ["GET", "PUT"]
    end

    test "requests and documents name the host, and only the grants the target of agents", ctx do
      assert {ctx.client.audience, ctx.client.target} == {"vz", "vz-1"}
      switch!(ctx, "exos")
      add!(ctx, "claude", true)

      assert for(%{claims: claims} <- requests(ctx), do: claims["target"]) == ["vz", "vz"]
      document = ExOSPolicy.document(ctx.policy)
      assert document["target"] == "vz"
      assert document["grants"] |> Enum.map(& &1["targets"]) |> Enum.uniq() == [["vz-1"]]

      # A client that has them the wrong way round reads and changes nothing.
      wrong = %{ctx.client | audience: "vz-1", target: "vz"}
      assert {:error, {:refused, _}} = Policy.read(wrong, 5_000)
      assert {:error, {:refused, _}} = Policy.replace(wrong, document, 5_000)

      # exOS checks the document apart from the request.
      other = %{document | "target" => "vz-1", "revision" => document["revision"] + 1}
      refused = {:error, {:refused, "policy_wrong_target"}}
      assert Policy.replace(ctx.client, other, 5_000) == refused
      assert ExOSPolicy.document(ctx.policy) == document
    end

    test "the encoded owner grants fit at the byte limit and one byte more sends nothing", ctx do
      document = full_document()
      body = OwnerGrants.encode(document)
      assert byte_size(body) == 262_144
      assert :ok = Policy.replace(ctx.client, document, 5_000)
      assert [%{method: "PUT", body: ^body}] = requests(ctx)

      # A second revision digit adds one byte without invalidating any field.
      larger = %{document | "revision" => 10}
      assert byte_size(OwnerGrants.encode(larger)) == 262_145

      assert {:error, {:not_sent, "policy_too_large"}} =
               Policy.replace(ctx.client, larger, 5_000)

      assert methods(ctx) == ["PUT"]
      assert ExOSPolicy.document(ctx.policy) == document

      smaller = update_in(larger["grants"], &Enum.take(&1, 1))
      assert :ok = Policy.replace(ctx.client, smaller, 5_000)
      assert methods(ctx) == ["PUT", "PUT"]
      assert ExOSPolicy.document(ctx.policy) == smaller
    end

    test "an oversized replacement is distinct from an unavailable exOS" do
      assert Router.describe({:agreement, {:not_sent, "policy_too_large"}}) ==
               {409, "conflict",
                "Macus could not add the proposed grants because they exceed the exOS limit of 262,144 bytes. No token was issued"}

      assert Router.describe({:agreement, {:not_sent, "policy_grant_limit"}}) ==
               {409, "conflict",
                "Macus could not add the proposed grants. exOS allows at most 256 grant entries. No token was issued"}

      assert {503, "exos_unavailable", _} = Router.describe({:agreement, {:not_sent, "timeout"}})
    end

    test "old or malformed policy fields cannot be read or sent back", ctx do
      baseline = ExOSPolicy.baseline()
      [reads | _] = baseline["grants"]
      grant = reads |> Map.delete("new_principals") |> Map.put("principals", ["agent:look"])

      owner =
        baseline
        |> Map.drop(["owners"])
        |> Map.merge(%{"kind" => "owner_grants", "issuer" => "macus:owner", "grants" => [grant]})

      # Send invalid replies directly, without asking the fixture to evaluate them.
      reply = start_supervised!({Agent, fn -> nil end})
      replace_router!(ctx, fn _ -> {200, [], Agent.get(reply, &Jason.encode!/1)} end)

      invalid = [
        %{"projects" => ["agents"]},
        %{"projects" => [], "namespaces" => ["agents"]},
        %{"namespaces" => "agents"},
        %{"namespaces" => [nil]},
        %{"namespaces" => ["agents", "agents"]},
        %{"namespaces" => ["a/b"]},
        %{"namespaces" => [String.duplicate("a", 256)]},
        %{"namespaces" => Enum.map(1..257, &to_string/1)}
      ]

      for section <- ["grants", "approvers", "operator_readers"],
          fields <- if(section == "approvers", do: [%{} | invalid], else: invalid) do
        malformed = fn document ->
          update_in(document, [section, Access.at(0)], fn entry ->
            entry |> Map.delete("namespaces") |> Map.merge(fields)
          end)
        end

        for {base, current} <- [{malformed.(baseline), owner}, {baseline, malformed.(owner)}] do
          Agent.update(reply, fn _ ->
            %{
              "target" => "vz",
              "baseline" => %{"document" => base},
              "owner_grants" => %{"revision" => 1, "digest" => "test", "document" => current}
            }
          end)

          assert {:error, {:unknown, "invalid_response"}} = Policy.read(ctx.client, 5_000)
        end

        assert {:error, {:not_sent, "policy_malformed"}} =
                 Policy.replace(ctx.client, malformed.(owner), 5_000)
      end

      refute "PUT" in methods(ctx)

      # Unlike an approver, a grant may omit namespaces and names no project then.
      no_projects = update_in(owner, ["grants", Access.at(0)], &Map.delete(&1, "namespaces"))
      replace_router!(ctx, ExOSPolicy.handler(ctx.policy))
      assert :ok = Policy.replace(ctx.client, no_projects, 5_000)
      assert {:ok, %{document: ^no_projects}} = Policy.read(ctx.client, 5_000)
      assert ExOSPolicy.allowed(ctx.policy, "agent:look") == []
    end

    test "a new token with the same access needs nothing from exOS", ctx do
      switch!(ctx, "exos")
      add!(ctx, "claude", true)
      settled!(ctx)
      down!(ctx)

      {token, client} = add!(ctx, "claude", true)
      complete!(ctx, "claude", client)
      assert access(ctx, token) == :changes

      assert states(ctx) == [
               {"agent:claude", "changes", "active"},
               {"agent:claude", "look", "active"}
             ]
    end

    test "a wider baseline gives an earlier agreement nothing", ctx do
      switch!(ctx, "exos")
      add!(ctx, "claude", true)
      before = entries(ctx, "claude")

      wider =
        update_in(ExOSPolicy.baseline()["grants"], fn [reads, containers] ->
          [reads, put_in(containers["limits"]["cpu"], 64)]
        end)

      ExOSPolicy.set(ctx.policy, baseline: wider)
      add!(ctx, "codex", true)
      assert entries(ctx, "claude") == before
    end

    test "everything else in the document stays", ctx do
      more =
        ExOSPolicy.baseline()
        |> Map.take(~w(format target approvers operator_readers))
        |> Map.merge(%{"kind" => "owner_grants", "issuer" => "macus:owner", "revision" => 7})

      [reads | _] = ExOSPolicy.baseline()["grants"]
      names = ["agent:claude", "agent:codex"]

      own =
        reads
        |> Map.delete("new_principals")
        |> Map.merge(%{"id" => "own", "principals" => names})

      document = Map.put(more, "grants", [own])
      ExOSPolicy.set(ctx.policy, current: document, used: {7, ExOSPolicy.digest(document)})

      switch!(ctx, "exos")
      add!(ctx, "claude", true)
      after_add = ExOSPolicy.document(ctx.policy)
      assert Map.drop(after_add, ["grants", "revision"]) == Map.drop(more, ["revision"])
      assert own in after_add["grants"]

      # Macus names agents, so one that is removed is in no entry any more.
      remove!(ctx, "claude")
      settled!(ctx)

      assert ExOSPolicy.document(ctx.policy)["grants"] == [
               %{own | "principals" => ["agent:codex"]}
             ]
    end
  end

  describe "an agreement that exOS does not take" do
    setup ctx do
      {token, _} = add!(ctx, "claude", true)
      switch!(ctx, "exos")
      settled!(ctx)
      %{token: token, tokens: token_count(ctx)}
    end

    for made <- [false, true] do
      test "for the baseline is refused without a request to change, made here: #{made}", ctx do
        narrow = update_in(ExOSPolicy.baseline()["grants"], &[hd(&1)])
        ExOSPolicy.set(ctx.policy, baseline: narrow)

        # The one in force is the last that Macus made, and has all open projects.
        if unquote(made) do
          run(ctx, fn ->
            Repo.insert!(%ExOSBaseline{
              revision: narrow["revision"],
              digest: ExOSPolicy.digest(narrow),
              projects: ["agents", "builds"],
              current_state: "active"
            })
          end)
        end

        sent = methods(ctx)

        assert {:error, {:agreement, {:refused, "policy_outside_baseline"}} = reason} =
                 add(ctx, "claude", true)

        assert {409, "conflict", message} = Router.describe(reason)
        assert message =~ "policy_outside_baseline"
        assert methods(ctx) == sent ++ ["GET"]
        unchanged!(ctx, "refused")
      end
    end

    test "by its answer is refused", ctx do
      ExOSPolicy.set(ctx.policy, put: {:refused, 409, "policy_clock_unreliable"})

      assert {:error, {:agreement, {:refused, "policy_clock_unreliable"}}} =
               add(ctx, "claude", true)

      unchanged!(ctx, "refused")
      assert [%{current_state: "refused"} | _] = changes(ctx)
    end

    test "while it does not run is not sent", ctx do
      down!(ctx)
      assert {:error, {:agreement, {:not_sent, _}} = reason} = add(ctx, "claude", true)
      assert {503, "exos_unavailable", _} = Router.describe(reason)
      unchanged!(ctx, "refused")
    end

    for how <- [:lost, :unavailable] do
      test "(#{how}) but has after all, as it says when asked, is made", ctx do
        ExOSPolicy.set(ctx.policy, put: unquote(how))
        before = length(requests(ctx))
        {token, _} = add!(ctx, "claude", true)
        assert access(ctx, token) == :changes
        assert ctx |> methods() |> Enum.drop(before) == ["GET", "PUT", "GET"]
        assert [%{current_state: "active"} | _] = changes(ctx)
      end
    end

    test "but answers for another document is not made", ctx do
      replace_router!(ctx, fn request ->
        if request.method == "PUT" do
          sent = Jason.decode!(request.body)

          other = %{
            "result" => "activated",
            "revision" => sent["revision"],
            "digest" => "sha256:0"
          }

          {200, [], Jason.encode!(other)}
        else
          ExOSPolicy.handler(ctx.policy).(request)
        end
      end)

      assert {:error, {:agreement, {:unknown, "invalid_response"}}} = add(ctx, "claude", true)
      unchanged!(ctx, "unanswered")
    end

    test "for one of two agent projects is refused whole", ctx do
      switch!(ctx, "direct")
      settled!(ctx)
      StoreFixtures.projects!(ctx.state, ctx.uid, ["agents", "builds"])
      switch!(ctx, "exos")

      narrow =
        update_in(ExOSPolicy.baseline()["grants"], fn [reads, containers] ->
          [reads, %{containers | "namespaces" => ["agents"]}]
        end)

      ExOSPolicy.set(ctx.policy, baseline: narrow)

      assert {:error, {:agreement, {:refused, "policy_outside_baseline"}}} =
               add(ctx, "claude", true)

      assert for({@create, project} <- allowed(ctx, "claude"), do: project) == []
    end

    test "is over when exOS has another document under its revision", ctx do
      ExOSPolicy.set(ctx.policy, put: :held)
      assert {:error, _} = add(ctx, "claude", true)
      [%{revision: revision} | _] = changes(ctx)
      other = %{ExOSPolicy.document(ctx.policy) | "revision" => revision}
      used = {revision, ExOSPolicy.digest(other)}
      ExOSPolicy.set(ctx.policy, current: other, used: used, put: :answered)

      settled!(ctx)
      assert [%{current_state: "superseded"} | _] = changes(ctx)
      assert [{409, _}] = ExOSPolicy.arrive(ctx.policy)
      assert allowed(ctx, "claude") == reads()
    end

    test "without an answer and without a look at the policy is taken back", ctx do
      ExOSPolicy.set(ctx.policy, put: :lost)
      parent = self()

      # exOS takes the document and then answers nothing more.
      replace_router!(ctx, fn request ->
        answer = ExOSPolicy.handler(ctx.policy).(request)
        if request.method == "PUT", do: ExOSPolicy.set(ctx.policy, get: :lost)
        send(parent, request.method)
        answer
      end)

      assert {:error, {:agreement, {:unknown, _}} = reason} = add(ctx, "claude", true)
      assert {503, "exos_unavailable", message} = Router.describe(reason)
      assert message =~ "not known"
      assert {@create, "agents"} in allowed(ctx, "claude")
      unchanged!(ctx, "unanswered")

      # While exOS says nothing about its policy, nothing else is sent.
      flush()
      settle(ctx)
      assert flush() == ["GET"]

      ExOSPolicy.set(ctx.policy, put: :answered, get: :ok)
      settled!(ctx)
      assert flush() == ["GET", "PUT"]
      assert allowed(ctx, "claude") == reads()
      assert {"agent:claude", "changes", "unanswered"} not in states(ctx)
      assert access(ctx, ctx.token) == :look_only
    end

    test "that arrives late does nothing once it is given up", ctx do
      ExOSPolicy.set(ctx.policy, put: :held)
      assert {:error, {:agreement, {:unknown, _}}} = add(ctx, "claude", true)
      unchanged!(ctx, "unanswered")

      # The policy does not have it. That is no answer yet: it can still arrive.
      ExOSPolicy.set(ctx.policy, put: {:refused, 409, "policy_clock_unreliable"})
      settle(ctx)
      assert {"agent:claude", "changes", "unanswered"} in states(ctx)

      # Another agreement waits for that, and takes nothing from the agent.
      assert {:error, _} = add(ctx, "claude", true)
      assert {"agent:claude", "changes", "unanswered"} in states(ctx)
      assert access(ctx, ctx.token) == :look_only

      ExOSPolicy.set(ctx.policy, put: :answered)
      settled!(ctx)
      assert [{409, %{"error" => %{"code" => "policy_older"}}}] = ExOSPolicy.arrive(ctx.policy)
      assert allowed(ctx, "claude") == reads()

      # No document was sent twice.
      bodies = for %{method: "PUT", body: body} <- requests(ctx), do: body
      assert Enum.uniq(bodies) == bodies
    end

    test "is taken back by a server that starts again, which reads first", ctx do
      ExOSPolicy.set(ctx.policy, put: :held)
      assert {:error, {:agreement, {:unknown, _}}} = add(ctx, "claude", true)
      :ok = stop_supervised(OwnerGrantsDelivery)
      [{200, _}] = ExOSPolicy.arrive(ctx.policy)
      assert {@create, "agents"} in allowed(ctx, "claude")

      ExOSPolicy.set(ctx.policy, put: :answered)
      before = length(requests(ctx))
      access!(ctx)
      settled!(ctx)
      assert ctx |> methods() |> Enum.drop(before) == ["GET", "PUT"]
      assert allowed(ctx, "claude") == reads()

      assert Enum.map(changes(ctx), & &1.current_state) |> Enum.take(2) == [
               "active",
               "replaced"
             ]
    end

    test "and the owner repeats is made once the rest of the first is gone", ctx do
      ExOSPolicy.set(ctx.policy, put: :held)
      assert {:error, _} = add(ctx, "claude", true)
      ExOSPolicy.set(ctx.policy, put: :answered)
      {token, _} = add!(ctx, "claude", true)
      assert access(ctx, token) == :changes
      assert [{409, _}] = ExOSPolicy.arrive(ctx.policy)
    end
  end

  describe "the end of access" do
    setup ctx do
      switch!(ctx, "exos")
      {token, client} = add!(ctx, "claude", true)
      add!(ctx, "codex", false)
      settled!(ctx)
      %{token: token, id: client.bearer_token.token_id}
    end

    test "by a removal while exOS is down is outstanding, and comes first when it is back", ctx do
      down!(ctx)
      remove!(ctx, "claude")
      assert access(ctx, ctx.token) == :none
      settle(ctx)

      outstanding = [
        {"agent:claude", "changes", "withdrawing"},
        {"agent:claude", "look", "withdrawing"},
        {"agent:codex", "look", "active"}
      ]

      assert states(ctx) == outstanding

      # The name again, now with a token that may only look.
      {token, _} = add!(ctx, "claude", false)
      assert access(ctx, token) == :none
      assert {:error, {:agreement, _}} = add(ctx, "claude", true)
      settle(ctx)
      assert states(ctx) == outstanding
      assert {@create, "agents"} in allowed(ctx, "claude")

      parent = self()

      up!(ctx, fn request ->
        if request.method == "PUT", do: send(parent, {:access, access(ctx, token), request.body})
        ExOSPolicy.handler(ctx.policy).(request)
      end)

      settled!(ctx)
      assert_received {:access, :none, first}
      refute first =~ "agent:claude"
      assert_received {:access, _, second}
      assert second =~ "macus:look:claude"
      assert allowed(ctx, "claude") == reads()
      assert allowed(ctx, "codex") == reads()
      assert access(ctx, token) == :look_only
    end

    test "whose confirmation is lost stays outstanding until exOS is asked", ctx do
      ExOSPolicy.set(ctx.policy, put: :held)
      remove!(ctx, "claude")
      settle(ctx)
      assert {"agent:claude", "changes", "withdrawing"} in states(ctx)
      [{200, _}] = ExOSPolicy.arrive(ctx.policy)

      # It arrived after all, so there is nothing to send.
      before = length(requests(ctx))
      settled!(ctx)
      assert ctx |> methods() |> Enum.drop(before) == ["GET"]
      assert states(ctx) == [{"agent:codex", "look", "active"}]
    end

    test "while exOS takes a document that still has the agent stays outstanding", ctx do
      down!(ctx)
      parent = self()

      up!(ctx, fn request ->
        if request.method == "PUT" and "agent:claude" in named(request.body) do
          remove!(ctx, "claude")
          send(parent, {:states, states(ctx)})
        end

        ExOSPolicy.handler(ctx.policy).(request)
      end)

      add!(ctx, "other", true)
      assert_received {:states, [{"agent:claude", "changes", "withdrawing"} | _]}
      assert {"agent:claude", "changes", "withdrawing"} in states(ctx)
      assert {@create, "agents"} in allowed(ctx, "claude")
      settled!(ctx)
      assert allowed(ctx, "claude") == []
    end

    test "to an earlier choice of operations comes before the new one", ctx do
      run(ctx, fn ->
        Repo.query!(
          "UPDATE agent_grants SET operations = '[\"incus_instance_old\"]' " <>
            "WHERE access = 'changes'"
        )
      end)

      # What the owner agreed to stays until the owner agrees again.
      settled!(ctx)
      assert access(ctx, ctx.token) == :changes
      before = length(requests(ctx))
      {token, _} = add!(ctx, "claude", true)
      assert ctx |> methods() |> Enum.drop(before) == ["GET", "PUT", "GET", "PUT"]
      assert access(ctx, token) == :changes
      assert {"agent:claude", "changes", "active"} in states(ctx)
    end

    test "to changes alone takes back only those", ctx do
      down!(ctx)
      {token, client} = add!(ctx, "claude", false)
      assert access(ctx, token) == :look_only
      complete!(ctx, "claude", client)
      assert {access(ctx, ctx.token), access(ctx, token)} == {:none, :none}

      up!(ctx)
      settled!(ctx)
      assert access(ctx, token) == :look_only
      assert allowed(ctx, "claude") == reads()
    end

    test "by the token's ID, its expiry or a failed setup counts too", ctx do
      run(ctx, fn -> {:ok, _, false} = BearerTokens.revoke(ctx.uid, ctx.id) end)
      settled!(ctx)
      assert allowed(ctx, "claude") == []

      soon = DateTime.add(DateTime.utc_now(), 3_600)
      add!(ctx, "claude", true, expires_at: soon)
      settled!(ctx)
      assert {@create, "agents"} in allowed(ctx, "claude")

      assert {:ok, %{bearer_tokens: 1}} = Expiry.run(ctx.store, DateTime.add(soon, 1))
      assert {"agent:claude", "changes", "withdrawing"} in states(ctx)
      settled!(ctx)
      assert allowed(ctx, "claude") == []

      # `macus` could not write the file, and takes the new token back.
      add!(ctx, "claude", false)
      {_, failed} = add!(ctx, "claude", true)
      settled!(ctx)
      remove!(ctx, "claude", failed.bearer_token.token_id)
      settled!(ctx)
      assert allowed(ctx, "claude") == reads()
    end

    test "is not half recorded when a token expires", ctx do
      soon = DateTime.add(DateTime.utc_now(), 3_600)
      {token, client} = add!(ctx, "claude", true, expires_at: soon)
      complete!(ctx, "claude", client)
      later = DateTime.add(soon, 1)

      run(ctx, fn ->
        Repo.query!(
          "CREATE TRIGGER stuck BEFORE UPDATE ON agent_grants BEGIN SELECT RAISE(ABORT, 'x'); END"
        )
      end)

      # The withdrawal cannot be stored, so the token does not count as expired.
      try do
        run(ctx, fn -> BearerTokens.expire_due(later) end)
      catch
        _, _ -> :failed
      end

      assert run(ctx, fn -> BearerTokens.get(token).current_state end) == "active"

      run(ctx, fn ->
        Repo.query!("DROP TRIGGER stuck")
        assert BearerTokens.expire_due(later) >= 1
      end)

      assert {"agent:claude", "changes", "withdrawing"} in states(ctx)
    end

    test "that exOS forgot is noticed while Macus runs", ctx do
      # Settled grants are not compared each time.
      before = length(requests(ctx))
      settled!(ctx)
      assert length(requests(ctx)) == before

      :ok = stop_supervised(OwnerGrantsDelivery)
      access!(ctx, verify_ms: 0)
      settled!(ctx)
      ExOSPolicy.set(ctx.policy, current: nil)
      settled!(ctx)
      assert access(ctx, ctx.token) == :look_only
      for name <- ["claude", "codex"], do: assert(allowed(ctx, name) == reads())

      # Silence is no loss.
      add!(ctx, "claude", true)
      down!(ctx)
      assert {:error, {:not_sent, _}} = settle(ctx)
      assert {"agent:claude", "changes", "active"} in states(ctx)
    end

    test "that exOS forgot is not given back without the owner", ctx do
      ExOSPolicy.set(ctx.policy, current: nil)
      :ok = stop_supervised(OwnerGrantsDelivery)
      access!(ctx)
      settled!(ctx)

      # Reads need no agreement. exOS has used higher revisions than it shows.
      assert access(ctx, ctx.token) == :look_only
      for name <- ["claude", "codex"], do: assert(allowed(ctx, name) == reads())
    end
  end

  describe "a project that the owner closes" do
    setup ctx do
      StoreFixtures.projects!(ctx.state, ctx.uid, ["agents", "builds"])
      switch!(ctx, "exos")
      :ok
    end

    for {limit, code} <- [bytes: "policy_too_large", grants: "policy_grant_limit"],
        author <- [:macus, :owner] do
      test "a new read at the #{limit} limit cannot block closing, approvers of #{author}", ctx do
        {token, _} = add!(ctx, "claude", true)
        settled!(ctx)
        full = at_limit(ExOSPolicy.document(ctx.policy), unquote(limit))
        full = %{full | "revision" => full["revision"] + 1}
        assert [_] = full["operator_readers"]
        assert [_, _] = full["approvers"]

        ExOSPolicy.set(ctx.policy,
          current: full,
          used: {full["revision"], ExOSPolicy.digest(full)}
        )

        # Only in a document that Macus sent the entries are its own.
        if unquote(author) == :macus do
          run(ctx, fn ->
            full["revision"]
            |> Store.OwnerGrants.create!(ExOSPolicy.digest(full), ["agents", "builds"])
            |> Store.OwnerGrants.answer!("lose")
          end)
        end

        add!(ctx, "other", false)
        before = length(requests(ctx))
        close!(ctx, ["agents"])
        assert closing(ctx) == ["builds"]
        assert {:error, {:not_sent, unquote(code)}} = settle(ctx)
        assert closing(ctx) == []
        assert access(ctx, token) == :changes
        reduced = ExOSPolicy.document(ctx.policy)
        expected = update_in(full, ["grants", Access.all(), "namespaces"], &(&1 -- ["builds"]))

        expected =
          if unquote(author) == :macus,
            do: Map.update!(expected, "approvers", &Enum.take(&1, 1)),
            else: expected

        assert reduced["revision"] > full["revision"]
        assert reduced == %{expected | "revision" => reduced["revision"]}
        assert {"agent:other", "look", "requested"} in states(ctx)
        assert reach(ctx, "other") == %{"agents" => "refused"}

        records = changes(ctx)
        for _ <- 1..2, do: assert({:error, {:not_sent, unquote(code)}} == settle(ctx))
        assert changes(ctx) == records
        assert Enum.count(Enum.drop(requests(ctx), before), &(&1.method == "PUT")) == 1

        # A requested read is still retried when space becomes available.
        smaller = update_in(reduced["grants"], &Enum.drop(&1, -1))

        ExOSPolicy.set(ctx.policy,
          current: smaller,
          used: {smaller["revision"], ExOSPolicy.digest(smaller)}
        )

        settled!(ctx)
        assert reach(ctx, "other") == %{"agents" => "working"}
        assert pairs(ctx, "other") == pairs(["agents"], @reads)
      end
    end

    test "a closed project whose confirmation is lost is confirmed at the limit too", ctx do
      {token, _} = add!(ctx, "claude", true)
      settled!(ctx)
      full!(ctx, 256)
      add!(ctx, "other", false)
      close!(ctx, ["agents"])
      lost!(ctx)
      assert pairs(ctx, "claude") == pairs(["agents"], [@create | @reads])
      assert {access(ctx, token), closing(ctx)} == {:none, ["builds"]}

      # exOS has it already. The read of the other agent still does not fit.
      records = length(changes(ctx))
      assert {:error, {:not_sent, "policy_grant_limit"}} = settle(ctx)
      assert {access(ctx, token), closing(ctx)} == {:changes, []}
      assert length(changes(ctx)) == records
    end

    test "an agent whose read never fitted can be removed at the limit", ctx do
      add!(ctx, "claude", true)
      settled!(ctx)
      full!(ctx, 256)
      for name <- ["one", "two"], do: add!(ctx, name, false)
      assert {:error, {:not_sent, "policy_grant_limit"}} = settle(ctx)
      records = changes(ctx)
      remove!(ctx, "one")
      assert {"agent:one", "look", "withdrawing"} in states(ctx)
      assert {:error, {:not_sent, "policy_grant_limit"}} = settle(ctx)
      refute Enum.any?(states(ctx), &(elem(&1, 0) == "agent:one"))
      assert {"agent:two", "look", "requested"} in states(ctx)
      assert changes(ctx) == records
    end

    test "a read that exOS took without an answer stays when another does not fit", ctx do
      add!(ctx, "claude", true)
      settled!(ctx)
      full!(ctx, 255)
      add!(ctx, "one", false)
      lost!(ctx)
      assert pairs(ctx, "one") == pairs(["agents", "builds"], @reads)
      assert {"agent:one", "look", "requested"} in states(ctx)

      records = length(changes(ctx))
      add!(ctx, "two", false)
      assert {:error, {:not_sent, "policy_grant_limit"}} = settle(ctx)
      assert {"agent:one", "look", "active"} in states(ctx)
      assert {"agent:two", "look", "requested"} in states(ctx)
      assert pairs(ctx, "one") == pairs(["agents", "builds"], @reads)
      assert length(changes(ctx)) == records
    end

    test "a read that exOS took stays while a later document is on its way", ctx do
      add!(ctx, "claude", true)
      settled!(ctx)
      full!(ctx, 254)
      add!(ctx, "one", false)
      lost!(ctx)
      taken = pairs(["agents", "builds"], @reads)
      assert pairs(ctx, "one") == taken

      # exOS shows the first read. The document with the second one does not arrive.
      add!(ctx, "two", false)
      ExOSPolicy.set(ctx.policy, put: :held)
      assert {:error, {:unknown, _}} = settle(ctx)
      assert {"agent:one", "look", "active"} in states(ctx)
      assert {"agent:two", "look", "requested"} in states(ctx)

      add!(ctx, "three", false)
      ExOSPolicy.set(ctx.policy, put: :answered)
      assert {:error, {:not_sent, "policy_grant_limit"}} = settle(ctx)
      assert pairs(ctx, "one") == taken
      assert [{409, _}] = ExOSPolicy.arrive(ctx.policy)
      assert pairs(ctx, "two") == []
    end

    test "a read that exOS took loses only the closed project while a document is open", ctx do
      add!(ctx, "claude", true)
      settled!(ctx)
      full!(ctx, 254)
      add!(ctx, "one", false)
      lost!(ctx)

      # The record cannot follow yet, because exOS still has the closed project.
      close!(ctx, ["agents"])
      add!(ctx, "two", false)
      ExOSPolicy.set(ctx.policy, put: :held)
      assert {:error, {:unknown, _}} = settle(ctx)
      assert {"agent:one", "look", "requested"} in states(ctx)

      add!(ctx, "three", false)
      ExOSPolicy.set(ctx.policy, put: :answered)
      assert {:error, {:not_sent, "policy_grant_limit"}} = settle(ctx)
      assert pairs(ctx, "one") == pairs(["agents"], @reads)
      assert {"agent:one", "look", "active"} in states(ctx)
      assert closing(ctx) == []
    end

    for {count, room} <- [{250, "with room"}, {256, "at the limit"}] do
      test "entries from an earlier store are never taken over, #{room}", ctx do
        # exOS has more for this name than Macus asks for: another project and more operations.
        old = fn id, index, more ->
          ExOSPolicy.baseline()["grants"]
          |> Enum.at(index)
          |> Map.delete("new_principals")
          |> Map.merge(%{"id" => id, "principals" => ["agent:one"]})
          |> Map.merge(more)
        end

        add!(ctx, "claude", true)
        settled!(ctx)
        full = ExOSPolicy.document(ctx.policy)
        stale = [old.("macus:look:one:0", 0, %{}), old.("macus:changes:one:1", 1, %{})]
        full = %{full | "grants" => full["grants"] ++ stale}
        ExOSPolicy.set(ctx.policy, current: full)
        full!(ctx, unquote(count))

        add!(ctx, "one", false)
        for name <- ["two", "three", "four"], do: add!(ctx, name, false)
        settle(ctx)
        look = pairs(ctx, "one")
        assert look -- pairs(["agents", "builds"], @reads) == []

        if unquote(count) == 256,
          do: assert({"agent:one", "look", "requested"} in states(ctx)),
          else: assert(look == pairs(["agents", "builds"], @reads))
      end
    end

    test "an earlier entry that exOS cannot use for a read is written again", ctx do
      add!(ctx, "claude", true)
      settled!(ctx)
      add!(ctx, "one", false)
      settled!(ctx)
      wanted = entries(ctx, "one")
      other = %{ExOSPolicy.document(ctx.policy) | "grants" => document(ctx) -- wanted}

      for change <- [%{"approval" => "always"}, %{"targets" => []}] do
        remove!(ctx, "one")
        settled!(ctx)
        useless = Enum.map(wanted, &Map.merge(&1, change))
        now = %{other | "grants" => other["grants"] ++ useless}
        now = %{now | "revision" => ExOSPolicy.revision(ctx.policy)}
        ExOSPolicy.set(ctx.policy, current: now)
        add!(ctx, "one", false)
        settled!(ctx)
        assert entries(ctx, "one") == wanted
      end
    end

    test "a leftover entry with too few reads goes when the baseline allows no more", ctx do
      some = @reads -- ["incus_instance_state_get"]
      both = ["agents", "builds"]
      ExOSPolicy.set(ctx.policy, baseline: baseline([{some, both, "restricted"}]))
      leftover!(ctx, [leftover("one", some, both)])
      add!(ctx, "one", false)
      assert {:error, {:refused, "policy_outside_baseline"}} = settle(ctx)
      assert document(ctx) == []
      assert states(ctx) == [{"agent:one", "look", "requested"}]
      assert {:error, {:refused, "policy_outside_baseline"}} = settle(ctx)
    end

    test "a leftover entry with too few reads counts only once it is written in full", ctx do
      both = ["agents", "builds"]
      part = leftover("one", ["incus_instance_get"], both)
      # Whole in one project is not enough for the other.
      whole = %{leftover("one", @reads, ["agents"]) | "id" => "macus:look:one:7"}

      for entries <- [[part], [part, whole], [Map.delete(whole, "namespaces")]] do
        leftover!(ctx, entries)
        add!(ctx, "one", false)
        ExOSPolicy.set(ctx.policy, put: {:refused, 409, "policy_busy"})
        assert {:error, {:refused, "policy_busy"}} = settle(ctx)
        assert states(ctx) == [{"agent:one", "look", "requested"}]

        ExOSPolicy.set(ctx.policy, put: :answered)
        settled!(ctx)
        assert states(ctx) == [{"agent:one", "look", "active"}]
        assert [%{"id" => "macus:look:one:0"}] = document(ctx)
        assert pairs(ctx, "one") == pairs(both, @reads)
        remove!(ctx, "one")
        settled!(ctx)
      end
    end

    test "a leftover entry loses a project where the baseline now asks", ctx do
      both = ["agents", "builds"]
      asks = {["incus_instance_get"], ["builds"], "always"}
      ExOSPolicy.set(ctx.policy, baseline: baseline([{@reads, both, "restricted"}, asks]))
      leftover!(ctx, [leftover("one", @reads, both)])
      add!(ctx, "one", false)
      settled!(ctx)
      assert states(ctx) == [{"agent:one", "look", "active"}]
      assert pairs(ctx, "one") == pairs(["agents"], @reads)
    end

    test "a leftover entry across two entries of the baseline is written as two", ctx do
      split = for project <- ["agents", "builds"], do: {@reads, [project], "restricted"}
      ExOSPolicy.set(ctx.policy, baseline: baseline(split))
      leftover!(ctx, [leftover("one", @reads, ["agents", "builds"])])
      add!(ctx, "one", false)
      settled!(ctx)
      assert [%{"namespaces" => ["agents"]}, %{"namespaces" => ["builds"]}] = document(ctx)
    end

    test "all reads in only some projects count, and the others follow", ctx do
      leftover!(ctx, [leftover("one", @reads, ["agents"])])
      add!(ctx, "one", false)
      ExOSPolicy.set(ctx.policy, put: {:refused, 409, "policy_busy"})
      assert {:error, {:refused, "policy_busy"}} = settle(ctx)
      assert states(ctx) == [{"agent:one", "look", "active"}]
      assert pairs(ctx, "one") == pairs(["agents"], @reads)

      # The next verification asks for the rest.
      ExOSPolicy.set(ctx.policy, put: :answered)
      :ok = stop_supervised(OwnerGrantsDelivery)
      access!(ctx, verify_ms: 0)
      settled!(ctx)
      assert pairs(ctx, "one") == pairs(["agents", "builds"], @reads)
    end

    test "a reduced document keeps a complete read and drops one with too few", ctx do
      add!(ctx, "claude", true)
      settled!(ctx)
      full!(ctx, 254)
      ExOSPolicy.set(ctx.policy, put: :held)
      add!(ctx, "two", false)
      assert {:error, {:unknown, _}} = settle(ctx)

      # That document can still arrive, so the records cannot follow yet.
      both = ["agents", "builds"]
      full = ExOSPolicy.document(ctx.policy)
      whole = leftover("whole", @reads, both)
      part = leftover("part", ["incus_instance_get"], both)
      now = %{full | "grants" => full["grants"] ++ [whole, part]}
      ExOSPolicy.set(ctx.policy, current: now, put: :answered)
      for name <- ["whole", "part"], do: add!(ctx, name, false)

      assert {:error, {:not_sent, "policy_grant_limit"}} = settle(ctx)
      assert pairs(ctx, "whole") == pairs(both, @reads)
      assert pairs(ctx, "part") == []
      assert length(document(ctx)) == 255
      assert {"agent:whole", "look", "active"} in states(ctx)
      assert {"agent:part", "look", "requested"} in states(ctx)
      assert [{409, _}] = ExOSPolicy.arrive(ctx.policy)
    end

    test "an agreement never takes over changes that exOS still has from earlier", ctx do
      add!(ctx, "claude", true)
      settled!(ctx)
      add!(ctx, "one", true)
      settled!(ctx)
      wanted = entries(ctx, "one")
      full = ExOSPolicy.document(ctx.policy)
      remove!(ctx, "one")
      settled!(ctx)

      wider =
        update_in(full, ["grants", Access.filter(&(&1 in wanted))], fn entry ->
          Map.merge(entry, %{"namespaces" => ["agents", "builds", "default"]})
        end)

      wider = %{wider | "revision" => ExOSPolicy.revision(ctx.policy)}
      ExOSPolicy.set(ctx.policy, current: wider)
      assert {@create, "default"} in pairs(ctx, "one")
      add!(ctx, "one", true)
      settled!(ctx)
      assert entries(ctx, "one") == wanted
    end

    test "a removal at the limit waits while an earlier document can still arrive", ctx do
      add!(ctx, "claude", true)
      settled!(ctx)
      full!(ctx, 255)
      ExOSPolicy.set(ctx.policy, put: :held)
      add!(ctx, "one", false)
      assert {:error, {:unknown, _}} = settle(ctx)

      # exOS does not have the read of this agent, but still can get it.
      remove!(ctx, "one")
      for name <- ["two", "three"], do: add!(ctx, name, false)
      ExOSPolicy.set(ctx.policy, put: {:refused, 409, "policy_busy"})
      assert {:error, {:refused, "policy_busy"}} = settle(ctx)
      assert {"agent:one", "look", "withdrawing"} in states(ctx)

      ExOSPolicy.set(ctx.policy, put: :answered)
      assert {:error, {:not_sent, "policy_grant_limit"}} = settle(ctx)
      refute Enum.any?(states(ctx), &(elem(&1, 0) == "agent:one"))
      assert [{409, _}] = ExOSPolicy.arrive(ctx.policy)
      assert pairs(ctx, "one") == []
    end

    test "closing a project comes before adding the reader to a full document", ctx do
      {token, _} = add!(ctx, "claude", true)
      settled!(ctx)
      full = ExOSPolicy.document(ctx.policy) |> Map.delete("operator_readers") |> full_document()
      assert byte_size(OwnerGrants.encode(full)) == 262_144
      ExOSPolicy.set(ctx.policy, current: full, used: {full["revision"], ExOSPolicy.digest(full)})

      close!(ctx, ["agents"])
      assert closing(ctx) == ["builds"]

      # exOS still has to accept the reduction. A refusal cannot confirm it.
      ExOSPolicy.set(ctx.policy, put: {:refused, 422, "policy_outside_baseline"})
      assert {:error, {:refused, "policy_outside_baseline"}} = settle(ctx)
      assert closing(ctx) == ["builds"]
      assert access(ctx, token) == :none
      assert ExOSPolicy.document(ctx.policy) == full

      ExOSPolicy.set(ctx.policy, put: :answered)
      before = length(requests(ctx))
      assert {:error, {:not_sent, "policy_too_large"}} = settle(ctx)
      assert closing(ctx) == []
      assert access(ctx, token) == :changes
      reduced = ExOSPolicy.document(ctx.policy)
      expected = update_in(full, ["grants", Access.all(), "namespaces"], &(&1 -- ["builds"]))
      assert reduced["revision"] > full["revision"]
      assert reduced == %{expected | "revision" => reduced["revision"]}
      assert [%{method: "GET"}, %{method: "PUT", body: sent}] = Enum.drop(requests(ctx), before)
      assert sent == OwnerGrants.encode(reduced)
      assert byte_size(sent) < 262_144

      {candidate, _own} =
        OwnerGrants.with_owner(reduced, ExOSPolicy.baseline(), ["agents"], ctx.client.target)

      assert byte_size(OwnerGrants.encode(candidate)) > 262_144

      # The closure succeeded, but a check still cannot report the roles repaired.
      records = changes(ctx)
      assert {:error, {:not_sent, "policy_too_large"}} = settle(ctx)
      assert changes(ctx) == records
      assert ExOSPolicy.document(ctx.policy) == reduced

      # With room for the reader again, one revision restores it.
      smaller = update_in(reduced["grants"], &Enum.drop(&1, -1))

      ExOSPolicy.set(ctx.policy,
        current: smaller,
        used: {smaller["revision"], ExOSPolicy.digest(smaller)}
      )

      settled!(ctx)
      restored = ExOSPolicy.document(ctx.policy)
      assert restored["operator_readers"] == ExOSPolicy.baseline()["operator_readers"]
      assert restored["grants"] == smaller["grants"]
    end

    test "ends there alone, and the agreement to the others stays", ctx do
      {token, _} = add!(ctx, "claude", true)
      {look, _} = add!(ctx, "codex", false)
      settled!(ctx)
      assert pairs(ctx, "claude") == pairs(["agents", "builds"], [@create | @reads])
      assert pairs(ctx, "codex") == pairs(["agents", "builds"], @reads)
      before = entries(ctx, "claude")
      ids = grant_ids(ctx)

      # A wider baseline gives the agreement nothing at this moment either.
      wider =
        update_in(ExOSPolicy.baseline()["grants"], fn [reads, containers] ->
          [reads, put_in(containers["limits"]["cpu"], 64)]
        end)

      ExOSPolicy.set(ctx.policy, baseline: wider)
      close!(ctx, ["agents"])

      # Macus signs nothing for them now, also not for the other project.
      assert {access(ctx, token), access(ctx, look)} == {:none, :none}
      assert closing(ctx) == ["builds"]
      assert %{"withdrawal_outstanding" => true, "allow_changes" => true} = shown(ctx)["claude"]
      refute shown(ctx)["claude"]["agreement_needed"]
      assert reach(ctx, "claude") == %{"agents" => {"waiting", "waiting"}}

      settled!(ctx)
      assert {access(ctx, token), access(ctx, look)} == {:changes, :look_only}
      assert closing(ctx) == []
      assert pairs(ctx, "claude") == pairs(["agents"], [@create | @reads])
      assert pairs(ctx, "codex") == pairs(["agents"], @reads)
      assert reach(ctx, "claude") == %{"agents" => {"working", "working"}}

      # The entries are the same but for the project, and so are the records.
      assert entries(ctx, "claude") == Enum.map(before, &%{&1 | "namespaces" => ["agents"]})
      assert grant_ids(ctx) == ids
      assert Enum.all?(run(ctx, &Grants.open/0), &(&1.projects == ["agents"]))
      assert last_event(ctx, "agent:claude", "changes") == {"narrow", "system:macus"}

      # Nothing more is sent, and the next token needs no agreement of exOS.
      sent = length(requests(ctx))
      settled!(ctx)
      assert length(requests(ctx)) == sent
      down!(ctx)
      assert {again, _} = add!(ctx, "claude", true)
      assert access(ctx, again) == :changes
    end

    test "stays outstanding while exOS is down, and only for its agents", ctx do
      {token, _} = add!(ctx, "claude", true)
      settled!(ctx)
      down!(ctx)
      close!(ctx, ["agents"])
      assert {:error, _} = settle(ctx)
      assert {access(ctx, token), closing(ctx)} == {:none, ["builds"]}

      # An agent without a grant there has nothing to wait for.
      {other, _} = add!(ctx, "codex", false)
      assert access(ctx, other) == :look_only

      # A new process does the same from the store.
      :ok = stop_supervised(OwnerGrantsDelivery)
      access!(ctx)
      assert access(ctx, token) == :none
      up!(ctx)
      settled!(ctx)
      assert {access(ctx, token), closing(ctx)} == {:changes, []}
    end

    test "whose confirmation is lost stays outstanding until exOS is asked", ctx do
      {token, _} = add!(ctx, "claude", true)
      settled!(ctx)
      close!(ctx, ["agents"])

      # exOS takes the document and then answers nothing more.
      replace_router!(ctx, fn request ->
        answer = ExOSPolicy.handler(ctx.policy).(request)
        if request.method == "PUT", do: ExOSPolicy.set(ctx.policy, get: :lost)
        answer
      end)

      ExOSPolicy.set(ctx.policy, put: :lost)
      assert {:error, {:unknown, _}} = settle(ctx)
      assert pairs(ctx, "claude") == pairs(["agents"], [@create | @reads])
      assert {access(ctx, token), closing(ctx)} == {:none, ["builds"]}

      ExOSPolicy.set(ctx.policy, put: :answered, get: :ok)
      settled!(ctx)
      assert {access(ctx, token), closing(ctx)} == {:changes, []}
      # The same agreement: exOS's answer was only late.
      assert last_event(ctx, "agent:claude", "changes") == {"narrow", "system:macus"}
    end

    test "while exOS takes a document that still has it stays outstanding", ctx do
      {token, _} = add!(ctx, "claude", true)
      settled!(ctx)
      test = self()

      replace_router!(ctx, fn request ->
        if request.method == "PUT" do
          send(test, {:put, self()})
          receive do: (:go -> :ok)
        end

        ExOSPolicy.handler(ctx.policy).(request)
      end)

      # The document for a new agent is on its way.
      add!(ctx, "codex", false)
      OwnerGrantsDelivery.kick(ctx.state)
      assert_receive {:put, router}, 5_000
      close!(ctx, ["agents"])
      OwnerGrantsDelivery.kick(ctx.state)
      send(router, :go)

      # The next one leaves the project out. Until it is there, nothing is confirmed.
      assert_receive {:put, router}, 5_000
      assert pairs(ctx, "codex") == pairs(["agents", "builds"], @reads)
      assert {access(ctx, token), closing(ctx)} == {:none, ["builds"]}
      assert {"agent:codex", "look", "requested"} in states(ctx)
      send(router, :go)
      settled!(ctx)
      assert {access(ctx, token), closing(ctx)} == {:changes, []}
      for name <- ["claude", "codex"], do: refute("builds" in projects(ctx, name))
    end

    test "while changes are being agreed to makes that agreement fail", ctx do
      test = self()
      {token, _} = add!(ctx, "claude", false)
      settled!(ctx)

      replace_router!(ctx, fn request ->
        if request.method == "PUT" do
          send(test, {:put, self()})
          receive do: (:go -> :ok)
        end

        ExOSPolicy.handler(ctx.policy).(request)
      end)

      adding = Task.async(fn -> add(ctx, "claude", true) end)
      assert_receive {:put, router}, 5_000
      close!(ctx, ["agents"])
      send(router, :go)
      assert Task.await(adding) == {:error, :state_changed}
      assert access(ctx, token) == :none

      OwnerGrantsDelivery.kick(ctx.state)
      assert_receive {:put, router}, 5_000
      send(router, :go)
      settled!(ctx)
      assert access(ctx, token) == :look_only
      assert pairs(ctx, "claude") == pairs(["agents"], @reads)
    end

    test "is confirmed first when changes are agreed to after it", ctx do
      {_, _} = add!(ctx, "claude", true)
      settled!(ctx)
      close!(ctx, ["agents"])
      {token, _} = add!(ctx, "claude", true)
      assert access(ctx, token) == :changes
      assert pairs(ctx, "claude") == pairs(["agents"], [@create | @reads])
    end

    test "as the last one ends all reads and leaves an agreement without a project", ctx do
      {token, _} = add!(ctx, "claude", true)
      {look, _} = add!(ctx, "codex", false)
      settled!(ctx)
      down!(ctx)
      close!(ctx, [])
      owner = Macus.Auth.owner_key(ctx.uid)

      for name <- ["claude", "codex"],
          do: assert(last_event(ctx, "agent:#{name}", "look") == {"withdraw", owner})

      assert last_event(ctx, "agent:claude", "changes") == {"activate", "system:macus"}
      assert {access(ctx, token), access(ctx, look)} == {:none, :none}
      assert closing(ctx) == ["agents", "builds"]

      up!(ctx)
      settled!(ctx)
      assert {closing(ctx), states(ctx)} == {[], [{"agent:claude", "changes", "active"}]}
      assert [%{projects: [], asked: []}] = run(ctx, &Grants.open/0)
      assert ExOSPolicy.document(ctx.policy)["grants"] == []

      # The agents stay connected, and nothing is asked for them.
      for name <- ["claude", "codex"] do
        assert %{"projects" => [], "project_access" => [], "withdrawal_outstanding" => false} =
                 shown(ctx)[name]
      end

      sent = length(requests(ctx))
      down!(ctx)
      assert {again, _} = add!(ctx, "claude", true)
      assert access(ctx, again) == :changes
      up!(ctx)
      assert {_, _} = add!(ctx, "later", false)
      settled!(ctx)
      assert length(requests(ctx)) <= sent
      assert ExOSPolicy.document(ctx.policy)["grants"] == []
    end

    test "leaves the owner's own entry too, which keeps everything else", ctx do
      [reads | _] = ExOSPolicy.baseline()["grants"]

      own = fn id, names, projects ->
        reads
        |> Map.delete("new_principals")
        |> Map.merge(%{"id" => id, "principals" => names, "namespaces" => projects})
      end

      names = ["agent:claude", "agent:codex"]

      document = %{
        "format" => "exos-policy/1",
        "kind" => "owner_grants",
        "issuer" => "macus:owner",
        "target" => ExOSPolicy.baseline()["target"],
        "revision" => 7,
        "grants" => [
          own.("both", names, ["agents", "builds", "default"]),
          own.("one", ["agent:claude"], ["builds"]),
          own.("none", ["agent:elsewhere"], ["builds"])
        ]
      }

      ExOSPolicy.set(ctx.policy, current: document, used: {7, ExOSPolicy.digest(document)})
      add!(ctx, "claude", false)
      settled!(ctx)
      close!(ctx, ["agents"])
      settled!(ctx)

      left = for %{"id" => id} = entry <- document(ctx), id in ~w(both one none), do: entry

      assert left == [
               own.("both", names, ["agents", "default"]),
               own.("none", ["agent:elsewhere"], ["builds"])
             ]
    end

    test "stays in the owner's own entry while an earlier document is on its way", ctx do
      [reads | _] = ExOSPolicy.baseline()["grants"]

      # The baseline allows these reads only with an approval. So Macus writes no
      # entry for the agents, and only the owner's own one names them.
      own =
        reads
        |> Map.delete("new_principals")
        |> Map.merge(%{
          "id" => "both",
          "approval" => "always",
          "operations" => @reads,
          "principals" => ["agent:claude", "agent:codex"],
          "namespaces" => ["agents", "builds"]
        })

      document = %{
        "format" => "exos-policy/1",
        "kind" => "owner_grants",
        "issuer" => "macus:owner",
        "target" => ExOSPolicy.baseline()["target"],
        "revision" => 7,
        "grants" => [own]
      }

      ExOSPolicy.set(ctx.policy,
        baseline: baseline([{@reads, ["agents", "builds"], "always"}]),
        current: document,
        used: {7, ExOSPolicy.digest(document)}
      )

      add!(ctx, "claude", false)
      add!(ctx, "codex", false)
      settle(ctx)
      test = self()

      replace_router!(ctx, fn request ->
        if request.method == "PUT" do
          send(test, {:put, self()})
          receive do: (:go -> :ok)
        end

        ExOSPolicy.handler(ctx.policy).(request)
      end)

      # Without codex, but still with the project.
      remove!(ctx, "codex")
      OwnerGrantsDelivery.kick(ctx.state)
      assert_receive {:put, router}, 5_000
      close!(ctx, ["agents"])
      OwnerGrantsDelivery.kick(ctx.state)
      send(router, :go)

      assert_receive {:put, router}, 5_000
      assert closing(ctx) == ["builds"]
      send(router, :go)
      settle(ctx)
      assert closing(ctx) == []

      assert document(ctx) == [
               %{own | "principals" => ["agent:claude"], "namespaces" => ["agents"]}
             ]
    end

    test "does not wait for reads that the baseline allows nowhere", ctx do
      ExOSPolicy.set(ctx.policy, baseline: baseline([{@reads, ["default"], "restricted"}]))
      add!(ctx, "look", false)
      assert {:error, {:refused, "policy_outside_baseline"}} = settle(ctx)
      close!(ctx, ["agents"])
      assert closing(ctx) == ["builds"]
      assert {:error, {:refused, "policy_outside_baseline"}} = settle(ctx)
      assert closing(ctx) == []
      assert [%{projects: ["agents"], current_state: "requested"}] = run(ctx, &Grants.open/0)
    end

    test "stays closed after a rollback, which ends the rest", ctx do
      {token, _} = add!(ctx, "claude", true)
      settled!(ctx)
      down!(ctx)
      close!(ctx, ["agents"])
      switch!(ctx, "direct")
      assert closing(ctx) == ["builds"]
      up!(ctx)
      settled!(ctx)
      assert {closing(ctx), states(ctx), access(ctx, token)} == {[], [], :none}
      switch!(ctx, "exos")
      settled!(ctx)
      assert pairs(ctx, "claude") == pairs(["agents"], @reads)
    end
  end

  test "two switches with a rollback between them give no token more", ctx do
    {first, _} = add!(ctx, "first", true)
    switch!(ctx, "exos")
    {second, _} = add!(ctx, "second", true)
    settled!(ctx)
    assert {@create, "agents"} in allowed(ctx, "second")

    switch!(ctx, "direct")
    assert {access(ctx, first), access(ctx, second)} == {:none, :none}
    assert {"agent:second", "changes", "withdrawing"} in states(ctx)

    # The second switch comes before exOS has heard of the rollback.
    down!(ctx)
    {third, _} = add!(ctx, "third", true)
    switch!(ctx, "exos")
    assert {access(ctx, second), access(ctx, third)} == {:none, :look_only}

    up!(ctx)
    settled!(ctx)

    for {name, token} <- [{"first", first}, {"second", second}, {"third", third}] do
      assert access(ctx, token) == :look_only
      assert allowed(ctx, name) == reads()
    end

    {fourth, _} = add!(ctx, "second", true)
    assert {access(ctx, second), access(ctx, fourth)} == {:look_only, :changes}

    switch!(ctx, "direct")
    settled!(ctx)
    assert ExOSPolicy.document(ctx.policy)["grants"] == []
  end

  describe "what the owner is shown" do
    test "on the direct route is today's, with the two new fields", ctx do
      add!(ctx, "look", false)
      add!(ctx, "change", true)
      new = %{"workload_route" => "direct", "agreement_needed" => false}

      # The client is configured and not asked.
      for client <- run(ctx, &Agents.list/0) do
        assert [shown] =
                 run(ctx, fn -> Agents.shown([client], fn -> flunk("asked") end) end)

        # The owner waits for no comparison with exOS.
        assert run(ctx, fn -> OwnerGrantsDelivery.settle(ctx.state) end) == :ok

        assert shown == Map.merge(Agents.to_map(client), new)
        assert shown["allow_changes"] == (client.name == "change")
      end
    end

    test "after a switch follows the route and not the token's scopes", ctx do
      add!(ctx, "look", false)
      add!(ctx, "change", true)
      switch!(ctx, "exos")
      settled!(ctx)
      assert %{"look" => look, "change" => change} = shown(ctx)
      through = %{"workload_route" => "exos", "projects" => ["agents"], "exos_answers" => true}
      assert Map.take(look, Map.keys(through)) == through
      assert Map.take(change, Map.keys(through)) == through
      assert {false, false} = {look["allow_changes"], look["agreement_needed"]}
      assert {false, true} = {change["allow_changes"], change["agreement_needed"]}
      assert "incus.write" in change["scopes"]

      add!(ctx, "change", true)
      # The client's earlier token is listed until the file is written.
      assert [{false, true}, {true, false}] =
               ctx
               |> shown_list()
               |> Enum.filter(&(&1["name"] == "change"))
               |> Enum.map(&{&1["allow_changes"], &1["agreement_needed"]})

      switch!(ctx, "direct")

      for client <- shown_list(ctx) do
        assert client["workload_route"] == "none"
        assert {false, false} = {client["allow_changes"], client["agreement_needed"]}
        refute Map.has_key?(client, "projects")
      end

      add!(ctx, "new", true)
      assert %{"workload_route" => "direct", "allow_changes" => true} = shown(ctx)["new"]
    end

    test "of a token whose time is over is no access, before the store marks it", ctx do
      expire = fn name ->
        past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)

        run(ctx, fn ->
          [client] = Enum.filter(Agents.list(), &(&1.name == name))
          Repo.update!(Ecto.Changeset.change(client.bearer_token, expires_at: past))
          assert client.bearer_token.current_state == "active"
        end)
      end

      state = &Map.take(&1, ~w(allow_changes agreement_needed token_state))

      # On the direct route the answer stays today's.
      add!(ctx, "early", true)
      expire.("early")
      today = %{"allow_changes" => true, "agreement_needed" => false, "token_state" => "active"}
      assert state.(shown(ctx)["early"]) == today

      switch!(ctx, "exos")
      add!(ctx, "claude", true)
      settled!(ctx)
      assert state.(shown(ctx)["claude"]) == today
      expire.("claude")
      over = %{"allow_changes" => false, "agreement_needed" => false, "token_state" => "expired"}
      assert state.(shown(ctx)["claude"]) == over
      assert state.(shown(ctx)["early"]) == over
    end

    test "says that exOS does not answer and that a withdrawal is outstanding", ctx do
      switch!(ctx, "exos")
      add!(ctx, "claude", true)
      add!(ctx, "codex", false)
      settled!(ctx)
      down!(ctx)
      remove!(ctx, "claude")
      add!(ctx, "claude", false)
      assert %{"claude" => claude, "codex" => codex} = shown(ctx)
      assert {true, false} = {claude["withdrawal_outstanding"], codex["withdrawal_outstanding"]}
      assert {false, false} = {claude["exos_answers"], codex["exos_answers"]}

      up!(ctx)
      settled!(ctx)
      assert %{"withdrawal_outstanding" => false, "exos_answers" => true} = shown(ctx)["claude"]
    end

    test "counts a refusal as an answer, and no client or a crash as none", ctx do
      answers? = fn -> OwnerGrantsDelivery.exos_answers?({__MODULE__, :client, [ctx.client]}) end
      assert answers?.()
      ExOSPolicy.set(ctx.policy, get: :lost)
      refute answers?.()
      replace_router!(ctx, fn _ -> {403, [], ~s({"error":{"code":"policy_forbidden"}})} end)
      assert answers?.()
      refute OwnerGrantsDelivery.exos_answers?(nil)
      refute OwnerGrantsDelivery.exos_answers?({__MODULE__, :missing, []})
    end
  end

  describe "access in a project counts as working" do
    setup ctx do
      StoreFixtures.projects!(ctx.state, ctx.uid, ["agents", "builds"])
      switch!(ctx, "exos")
      :ok
    end

    test "only once exOS has the grant, however long that takes", ctx do
      # Nothing was compared yet, and exOS has no owner grants at all.
      add!(ctx, "look", false)
      assert reach(ctx, "look") == %{"agents" => "waiting", "builds" => "waiting"}
      assert shown(ctx)["look"]["projects"] == ["agents", "builds"]
      assert shown(ctx)["look"]["exos_answers"] == true

      # It is sent and does not arrive.
      ExOSPolicy.set(ctx.policy, put: :held)
      settle(ctx)
      assert reach(ctx, "look") == %{"agents" => "waiting", "builds" => "waiting"}
      assert reads?(ctx, "look", "agents") == [false, false, false]

      # It arrives, and exOS says so before Macus has settled it.
      [{200, _}] = ExOSPolicy.arrive(ctx.policy)
      assert reach(ctx, "look") == %{"agents" => "working", "builds" => "working"}

      for name <- ["agents", "builds"],
          do: assert(reads?(ctx, "look", name) == [true, true, true])

      # Another agent does not have it because the first does.
      add!(ctx, "later", false)
      assert reach(ctx, "later") == %{"agents" => "waiting", "builds" => "waiting"}
    end

    test "not after exOS refused the grant, until it takes one", ctx do
      ExOSPolicy.set(ctx.policy, put: {:refused, 409, "policy_clock_unreliable"})
      add!(ctx, "look", false)
      assert {:error, {:refused, "policy_clock_unreliable"}} = settle(ctx)
      assert reach(ctx, "look") == %{"agents" => "refused", "builds" => "refused"}

      ExOSPolicy.set(ctx.policy, put: :answered)
      settled!(ctx)
      assert reach(ctx, "look") == %{"agents" => "working", "builds" => "working"}

      # The earlier refusal says nothing about the next agent.
      add!(ctx, "later", false)
      assert reach(ctx, "later") == %{"agents" => "waiting", "builds" => "waiting"}
    end

    test "only by a grant for this agent, gateway and target, and without limits" do
      caller = %{gateway: "macus", principal: "agent:look", target: "vz-1"}

      grant = %{
        "id" => "reads",
        "new_principals" => [%{"gateway" => "macus", "prefix" => "agent:"}],
        "targets" => ["vz-1"],
        "operations" => @reads,
        "namespaces" => ["agents"],
        "approval" => "restricted"
      }

      allowed = fn grant ->
        document = %{"grants" => [grant]}
        policy = %{status: "active", baseline: document, document: document}
        Permitted.projects(policy, "look", caller, @reads)
      end

      assert allowed.(grant) == ["agents"]
      assert allowed.(%{grant | "approval" => "normal"}) == []
      assert allowed.(Map.delete(grant, "namespaces")) == []
      named = grant |> Map.delete("new_principals") |> Map.put("principals", ["agent:look"])
      assert allowed.(named) == ["agents"]
      assert allowed.(%{named | "principals" => ["agent:other"]}) == []
      assert allowed.(%{grant | "targets" => ["vz-2"]}) == []
      assert allowed.(Map.put(grant, "limits", %{"cpu" => 1})) == []

      for new <- [
            %{"gateway" => "other", "prefix" => "agent:"},
            %{"gateway" => "macus", "prefix" => "owner:"},
            # exOS adds no agent whose name is only the prefix.
            %{"gateway" => "macus", "prefix" => "agent:look"}
          ],
          do: assert(allowed.(%{grant | "new_principals" => [new]}) == [])
    end

    test "not where the policy asks for an approval of reads", ctx do
      ExOSPolicy.set(ctx.policy, baseline: baseline([{@reads, ["agents", "builds"], "always"}]))
      add!(ctx, "look", false)
      assert reach(ctx, "look") == %{"agents" => "refused", "builds" => "refused"}
      assert {:error, {:refused, "policy_outside_baseline"}} = settle(ctx)
      assert reach(ctx, "look") == %{"agents" => "refused", "builds" => "refused"}
      assert ExOSPolicy.document(ctx.policy) == nil
    end

    test "a normal grant cannot provide unattended reads", ctx do
      ExOSPolicy.set(ctx.policy, baseline: baseline([{@reads, ["agents", "builds"], "normal"}]))
      add!(ctx, "look", false)
      assert reach(ctx, "look") == %{"agents" => "refused", "builds" => "refused"}
      assert {:error, {:refused, "policy_outside_baseline"}} = settle(ctx)
      refute "PUT" in methods(ctx)
    end

    test "not where another entry asks for one, which leaves the other projects", ctx do
      ExOSPolicy.set(ctx.policy,
        baseline:
          baseline([
            {@reads, ["agents", "builds"], "restricted"},
            {["incus_instance_get"], ["builds"], "always"}
          ])
      )

      add!(ctx, "look", false)
      assert reach(ctx, "look") == %{"agents" => "waiting", "builds" => "refused"}
      settled!(ctx)
      assert reach(ctx, "look") == %{"agents" => "working", "builds" => "refused"}
      assert reads?(ctx, "look", "agents") == [true, true, true]
      assert reads?(ctx, "look", "builds") == [false, false, false]
      assert [%{"namespaces" => ["agents"]}] = entries(ctx, "look")
    end

    test "not where the owner's own entry asks for one, although a search finds the reads", ctx do
      [grant | _] = ExOSPolicy.baseline()["grants"]

      own =
        grant
        |> Map.delete("new_principals")
        |> Map.merge(%{
          "id" => "own",
          "principals" => ["agent:look"],
          "namespaces" => ["builds"],
          "approval" => "always"
        })

      document = %{
        "format" => "exos-policy/1",
        "kind" => "owner_grants",
        "issuer" => "macus:owner",
        "target" => "vz",
        "revision" => 7,
        "grants" => [own]
      }

      ExOSPolicy.set(ctx.policy, current: document, used: {7, ExOSPolicy.digest(document)})
      add!(ctx, "look", false)
      assert finds?(ctx, "look") == [true, true, true]
      assert reach(ctx, "look") == %{"agents" => "waiting", "builds" => "refused"}
      settled!(ctx)
      assert finds?(ctx, "look") == [true, true, true]
      assert reads?(ctx, "look", "builds") == [false, false, false]
      assert reach(ctx, "look") == %{"agents" => "working", "builds" => "refused"}
    end

    test "in one of two projects, and in the other once the baseline has it", ctx do
      ExOSPolicy.set(ctx.policy, baseline: baseline([{@reads, ["agents"], "restricted"}]))
      add!(ctx, "look", false)
      settled!(ctx)
      assert reach(ctx, "look") == %{"agents" => "working", "builds" => "refused"}
      assert allowed(ctx, "look") == reads()

      ExOSPolicy.set(ctx.policy, baseline: ExOSPolicy.baseline())
      assert reach(ctx, "look") == %{"agents" => "working", "builds" => "waiting"}
      :ok = stop_supervised(OwnerGrantsDelivery)
      access!(ctx)
      settled!(ctx)
      assert reach(ctx, "look") == %{"agents" => "working", "builds" => "working"}
      assert {"agent:look", "look", "active"} in states(ctx)

      # Nothing is written again without a reason.
      before = ExOSPolicy.revision(ctx.policy)
      :ok = stop_supervised(OwnerGrantsDelivery)
      access!(ctx)
      settled!(ctx)
      assert ExOSPolicy.revision(ctx.policy) == before
    end

    test "in a project that the baseline adds while it takes another away", ctx do
      ExOSPolicy.set(ctx.policy, baseline: baseline([{@reads, ["agents"], "restricted"}]))
      add!(ctx, "look", false)
      settled!(ctx)

      # The entry that exOS has still fits the first of these.
      bounds = [{@reads, ["agents", "builds"], "restricted"}, {@reads, ["agents"], "always"}]
      ExOSPolicy.set(ctx.policy, baseline: baseline(bounds))
      assert reach(ctx, "look") == %{"agents" => "refused", "builds" => "waiting"}
      :ok = stop_supervised(OwnerGrantsDelivery)
      access!(ctx)
      settled!(ctx)
      assert reach(ctx, "look") == %{"agents" => "refused", "builds" => "working"}
      assert reads?(ctx, "look", "builds") == [true, true, true]
      assert [%{"namespaces" => ["builds"]}] = entries(ctx, "look")
    end

    test "only with all three reads", ctx do
      for missing <- @reads do
        ExOSPolicy.set(ctx.policy,
          current: nil,
          baseline:
            baseline([
              {@reads, ["agents"], "restricted"},
              {@reads -- [missing], ["builds"], "restricted"}
            ])
        )

        name = "no-" <> String.replace(missing, "_", "-")
        add!(ctx, name, false)
        settle(ctx)
        assert reach(ctx, name) == %{"agents" => "working", "builds" => "refused"}
      end
    end

    test "only while exOS has a policy in force and says so", ctx do
      add!(ctx, "claude", true)
      settled!(ctx)
      working = {"working", "working"}
      assert reach(ctx, "claude") == %{"agents" => working, "builds" => working}

      ExOSPolicy.set(ctx.policy, stopped: "clock_unreliable")
      refused = {"refused", "refused"}
      assert reach(ctx, "claude") == %{"agents" => refused, "builds" => refused}
      ExOSPolicy.set(ctx.policy, stopped: nil)

      unknown = {"unknown", "unknown"}

      replace_router!(ctx, fn _ -> {403, [], ~s({"error":{"code":"policy_forbidden"}})} end)
      assert reach(ctx, "claude") == %{"agents" => unknown, "builds" => unknown}
      assert shown(ctx)["claude"]["exos_answers"] == true

      # A grant in a form that Macus does not know.
      odd = [%{"id" => "odd", "principals" => ["agent:claude"]}]
      document = put_in(ExOSPolicy.document(ctx.policy)["grants"], odd)

      answer = %{
        "target" => "vz",
        "status" => "active",
        "baseline" => %{"document" => ExOSPolicy.baseline()},
        "owner_grants" => %{"revision" => 1, "digest" => "sha256:0", "document" => document}
      }

      replace_router!(ctx, fn _ -> {200, [], Jason.encode!(answer)} end)
      assert reach(ctx, "claude") == %{"agents" => unknown, "builds" => unknown}
      assert shown(ctx)["claude"]["exos_answers"] == true

      down!(ctx)
      assert reach(ctx, "claude") == %{"agents" => unknown, "builds" => unknown}
      assert shown(ctx)["claude"]["exos_answers"] == false
    end

    test "an unreadable policy is an answer but confirms no access", ctx do
      add!(ctx, "claude", true)
      settled!(ctx)
      unknown = {"unknown", "unknown"}

      old =
        update_in(ExOSPolicy.baseline(), ["grants", Access.at(0)], fn grant ->
          grant |> Map.delete("namespaces") |> Map.put("projects", ["agents"])
        end)

      reply = %{"target" => "vz", "status" => "active", "baseline" => %{"document" => old}}

      for body <- [Jason.encode!(reply), ~s({"target":"vz","baseline":{}}), "not JSON"] do
        replace_router!(ctx, fn _ -> {200, [], body} end)
        assert shown(ctx)["claude"]["exos_answers"] == true
        assert reach(ctx, "claude") == %{"agents" => unknown, "builds" => unknown}
        assert {:error, {:unknown, "invalid_response"}} = Policy.read(ctx.client, 5_000)
        refute "PUT" in methods(ctx)
      end

      # The same error can come from the transport with no HTTP response at all.
      replace_router!(ctx, fn _ -> {:raw, &:gen_tcp.send(&1, "nonsense\r\n\r\n")} end)
      assert {:error, {:unknown, "invalid_response"}} = Policy.read(ctx.client, 5_000)
      assert shown(ctx)["claude"]["exos_answers"] == false
      assert reach(ctx, "claude") == %{"agents" => unknown, "builds" => unknown}
    end

    test "a create needs the owner for this operation and project in both documents", ctx do
      add!(ctx, "claude", true)
      settled!(ctx)
      document = ExOSPolicy.document(ctx.policy)
      baseline = ExOSPolicy.baseline()
      # One for each project.
      assert [%{"namespaces" => ["agents"]} = entry, other] = document["approvers"]
      assert other == %{entry | "namespaces" => ["builds"]}
      entry = %{entry | "namespaces" => ["agents", "builds"]}
      working = {"working", "working"}
      sent = Enum.count(methods(ctx), &(&1 == "PUT"))

      for wrong <- [
            %{"targets" => ["vz"]},
            %{"principals" => ["other"]},
            %{"operations" => ["incus_instance_delete"]}
          ] do
        selectors = [Map.put(entry, "namespaces", ["agents"]), Map.merge(entry, wrong)]

        ExOSPolicy.set(ctx.policy,
          baseline: %{baseline | "approvers" => selectors},
          current: document
        )

        assert reach(ctx, "claude") == %{"agents" => working, "builds" => {"working", "refused"}}

        ExOSPolicy.set(ctx.policy,
          baseline: baseline,
          current: %{document | "approvers" => selectors}
        )

        assert reach(ctx, "claude") == %{"agents" => working, "builds" => {"working", "waiting"}}
      end

      # Listing is read-only even when the next reconciliation would add a selector.
      assert Enum.count(methods(ctx), &(&1 == "PUT")) == sent
    end

    test "for changes only while exOS has that grant", ctx do
      add!(ctx, "claude", true)
      settled!(ctx)
      document = ExOSPolicy.document(ctx.policy)

      without =
        update_in(document["grants"], fn grants ->
          Enum.reject(grants, &String.starts_with?(&1["id"], "macus:changes:"))
        end)

      ExOSPolicy.set(ctx.policy, current: without)
      lost = {"working", "refused"}
      assert reach(ctx, "claude") == %{"agents" => lost, "builds" => lost}
    end

    test "never while a withdrawal is outstanding, and again after it", ctx do
      add!(ctx, "claude", true)
      settled!(ctx)
      down!(ctx)
      {_, client} = add!(ctx, "claude", false)
      complete!(ctx, "claude", client)
      up!(ctx)

      # exOS still has the grants of the earlier access.
      assert reads?(ctx, "claude", "agents") == [true, true, true]
      assert reach(ctx, "claude") == %{"agents" => "waiting", "builds" => "waiting"}

      # Also when exOS confirms the end right after it said what it has.
      late = fn ->
        view = OwnerGrantsDelivery.view({__MODULE__, :client, [ctx.client]})
        settled!(ctx)
        view
      end

      [client] = run(ctx, fn -> Agents.shown(Agents.list(), late) end)
      assert client["withdrawal_outstanding"]
      assert Enum.map(client["project_access"], & &1["look"]) == ["waiting", "waiting"]
      assert reach(ctx, "claude") == %{"agents" => "working", "builds" => "working"}
    end

    test "never for a token that is over", ctx do
      {_, client} = add!(ctx, "claude", false)
      settled!(ctx)
      past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)

      run(ctx, fn ->
        token = Repo.preload(client, :bearer_token).bearer_token
        Repo.update!(Ecto.Changeset.change(token, expires_at: past))
      end)

      assert shown(ctx)["claude"]["project_access"] == []
    end

    test "exactly where exOS runs all three reads, for any policy", ctx do
      approvals = [nil, "restricted", "always"]
      get = ["incus_instance_get"]

      # Up to three baseline grants and two of the owner's, which overlap.
      policies =
        for a <- approvals, b <- approvals, c <- approvals, d <- approvals, e <- approvals do
          bounds = [
            {@reads, ["agents", "builds"], a},
            {get, ["builds"], b},
            {@reads -- get, ["builds"], c}
          ]

          {baseline(for {_, _, approval} = bound <- bounds, approval, do: bound),
           for(
             {p, approval} <- [{["agents"], d}, {["agents", "builds"], e}],
             approval,
             do: {p, approval}
           )}
        end

      caller = %{gateway: "macus", principal: "agent:look", target: "vz-1"}

      for {baseline, own} <- policies do
        grants =
          for {{projects, approval}, index} <- Enum.with_index(own) do
            %{
              "id" => "own-#{index}",
              "principals" => ["agent:look"],
              "targets" => ["vz-1"],
              "operations" => @reads,
              "namespaces" => projects,
              "approval" => approval
            }
          end

        document = %{"revision" => 1, "grants" => grants}
        ExOSPolicy.set(ctx.policy, baseline: baseline, current: document)
        {:ok, policy} = Policy.read(ctx.client, 5_000)

        expected =
          for name <- ["agents", "builds"],
              reads?(ctx, "look", name) == [true, true, true],
              do: name

        assert Permitted.projects(policy, "look", caller, @reads) == expected
      end
    end
  end

  test "on the direct route nothing is recorded or sent", ctx do
    {_, client} = add!(ctx, "claude", true)
    assert client.bearer_token.scopes == Agents.scopes(true)
    assert "incus.exec" in client.bearer_token.scopes
    complete!(ctx, "claude", client)
    remove!(ctx, "claude")
    settled!(ctx)
    assert {requests(ctx), changes(ctx)} == {[], []}
    assert run(ctx, fn -> Repo.all(Grant) end) == []
  end

  test "without a configured client nothing starts, and changes cannot be agreed to", ctx do
    gateway = struct(Macus.Gateway, state: ctx.state, uid: ctx.uid)
    assert OwnerGrantsDelivery.child_specs(gateway) == []
    assert OwnerGrantsDelivery.child_specs(nil) == []

    :ok = stop_supervised(OwnerGrantsDelivery)
    switch!(ctx, "exos")
    assert {:error, {:agreement, {:not_sent, "exos_unavailable"}}} = add(ctx, "claude", true)

    assert {:error, :agreement_needed} =
             run(ctx, fn -> Agents.add(ctx.uid, "claude", true) end)

    assert {_, _} = add!(ctx, "claude", false)
  end

  describe "a document that exOS has again" do
    setup ctx do
      switch!(ctx, "exos")
      {token, _} = add!(ctx, "claude", true)
      settled!(ctx)
      %{token: token, document: ExOSPolicy.document(ctx.policy)}
    end

    for state <- ~w(replaced refused superseded unanswered) do
      test "after it was #{state} is the same record", ctx do
        # What Macus wants, so that nothing is sent only because of this.
        again = %{ctx.document | "revision" => ctx.document["revision"] + 100}
        id = known!(ctx, again, unquote(state))
        assert %{current_state: unquote(state)} = record(ctx, again)
        before = length(requests(ctx))
        known = length(changes(ctx))

        has!(ctx, again)
        settled!(ctx)
        assert ctx |> methods() |> Enum.drop(before) == ["GET"]
        assert %{id: ^id, current_state: "active", names: names} = record(ctx, again)
        assert Map.keys(names["projects"]) == ["agents"]
        assert record(ctx, ctx.document).current_state == "replaced"
        assert length(changes(ctx)) == known
        assert access(ctx, ctx.token) == :changes

        # Macus goes on above it.
        add!(ctx, "other", false)
        settled!(ctx)
        assert ExOSPolicy.revision(ctx.policy) > again["revision"]
        assert %{id: ^id, current_state: "replaced"} = record(ctx, again)
      end
    end

    test "is over if a stopped process waited for its answer and exOS never got it", ctx do
      lost = %{ctx.document | "revision" => ctx.document["revision"] + 100}

      run(ctx, fn ->
        {:ok, _} =
          Repo.transaction(fn ->
            Store.OwnerGrants.create!(lost["revision"], ExOSPolicy.digest(lost))
          end)
      end)

      settled!(ctx)
      assert record(ctx, lost).current_state == "superseded"
      assert ExOSPolicy.revision(ctx.policy) > lost["revision"]
      assert events(ctx, record(ctx, lost).id) == ~w(send lose supersede)
    end

    test "from a backup is replaced again by what Macus wants", ctx do
      add!(ctx, "other", false)
      settled!(ctx)
      later = ExOSPolicy.document(ctx.policy)
      assert record(ctx, ctx.document).current_state == "replaced"
      id = record(ctx, ctx.document).id
      reads = allowed(ctx, "other")
      assert reads != []

      has!(ctx, ctx.document)
      # It looks at once after a start.
      :ok = stop_supervised(OwnerGrantsDelivery)
      access!(ctx)
      settled!(ctx)
      assert allowed(ctx, "other") == reads
      assert ExOSPolicy.revision(ctx.policy) > later["revision"]

      assert for(change <- changes(ctx), do: change.current_state) |> Enum.take(3) ==
               ["active", "replaced", "replaced"]

      assert events(ctx, id) == ~w(send activate replace activate replace)
    end

    test "after it had none is the same record, and so is none", ctx do
      for _ <- 1..2 do
        ExOSPolicy.set(ctx.policy, current: nil, used: nil)
        :ok = run(ctx, fn -> look!(0, nil) end)
        assert %{revision: 0, digest: nil} = run(ctx, &Store.OwnerGrants.active/0)
        has!(ctx, ctx.document)
        settled!(ctx)
      end

      all = run(ctx, fn -> Repo.all(OwnerGrant) end)
      assert Enum.count(all, &is_nil(&1.digest)) == 1
      assert Enum.count(all, &(&1.revision == ctx.document["revision"])) == 1
      assert record(ctx, ctx.document).current_state == "active"
    end
  end

  # exOS has `document` now.
  defp has!(ctx, document) do
    used = {document["revision"], ExOSPolicy.digest(document)}
    ExOSPolicy.set(ctx.policy, current: document, used: used)
    OwnerGrantsDelivery.compare(ctx.state)
  end

  # As if Macus had sent `document` before, and this became of it.
  defp known!(ctx, document, state) do
    run(ctx, fn ->
      {:ok, id} =
        Repo.transaction(fn ->
          revision = document["revision"]
          digest = ExOSPolicy.digest(document)
          present = Store.OwnerGrants.active()
          change = Store.OwnerGrants.create!(revision, digest, ["agents"])

          case state do
            "replaced" ->
              look!(revision, digest)

            "refused" ->
              Store.OwnerGrants.answer!(change, "refuse", "x")

            "unanswered" ->
              Store.OwnerGrants.answer!(change, "lose", "x")

            "superseded" ->
              Store.OwnerGrants.answer!(change, "lose", "x")
              look!(revision, "sha256:another")
          end

          look!(present.revision, present.digest)
          change.id
        end)

      id
    end)
  end

  defp look!(revision, digest) do
    Store.OwnerGrants.seen!(revision, digest, %{})
    :ok
  end

  defp events(ctx, id) do
    run(ctx, fn ->
      Repo.all(
        from e in Event.of(OwnerGrant),
          where: e.record_id == ^id,
          order_by: e.id,
          select: e.name
      )
    end)
  end

  defp record(ctx, document) do
    run(ctx, fn -> Repo.get_by!(OwnerGrant, digest: ExOSPolicy.digest(document)) end)
  end

  test "the graph is exactly this" do
    assert Governed.graph(Grant.Transitions) == [
             {"active", "active", "activate"},
             {"active", "active", "narrow"},
             {"active", "active", "see"},
             {"active", "active", "widen"},
             {"active", "withdrawing", "withdraw"},
             {"requested", "active", "activate"},
             {"requested", "refused", "refuse"},
             {"requested", "requested", "narrow"},
             {"requested", "requested", "widen"},
             {"requested", "unanswered", "lose"},
             {"requested", "withdrawing", "withdraw"},
             {"unanswered", "withdrawing", "withdraw"},
             {"unanswered", "withdrawn", "confirm"},
             {"withdrawing", "withdrawn", "confirm"}
           ]

    assert [%{governs: :current_state, lock: :lock_version}] = Grant.governors()
  end

  test "failures wait longer, up to five minutes" do
    assert Enum.map([0, 1, 2, 3, 4, 50], &OwnerGrantsDelivery.delay(30_000, &1)) ==
             [30_000, 60_000, 120_000, 240_000, 300_000, 300_000]
  end

  defp close!(ctx, names),
    do: run(ctx, fn -> {:ok, ^names} = Projects.set(ctx.uid, names) end)

  defp closing(ctx), do: run(ctx, &Grants.closing/0)
  defp document(ctx), do: ExOSPolicy.document(ctx.policy)["grants"]
  defp pairs(ctx, name) when is_map(ctx), do: allowed(ctx, name)

  defp pairs(projects, operations),
    do: Enum.sort(for operation <- operations, project <- projects, do: {operation, project})

  defp projects(ctx, name), do: ctx |> entries(name) |> Enum.flat_map(& &1["namespaces"])
  defp grant_ids(ctx), do: Enum.map(run(ctx, &Grants.open/0), & &1.id)

  # The last event of the last grant of this kind, and who caused it.
  defp last_event(ctx, principal, access) do
    run(ctx, fn ->
      Repo.one!(
        from e in Event.of(Grant),
          join: g in Grant,
          on: g.id == e.record_id,
          join: a in assoc(e, :actor),
          where: g.principal == ^principal and g.access == ^access,
          order_by: [desc: e.id],
          limit: 1,
          select: {e.name, a.key}
      )
    end)
  end

  defp shown(ctx), do: Map.new(shown_list(ctx), &{&1["name"], &1})

  defp shown_list(ctx) do
    view = fn -> OwnerGrantsDelivery.view({__MODULE__, :client, [ctx.client]}) end
    run(ctx, fn -> Agents.shown(Agents.list(), view) end)
  end

  # The state of `look` and `create` in each agent project.
  defp reach(ctx, name) do
    for %{"project" => project, "look" => look, "create" => create} <-
          shown(ctx)[name]["project_access"],
        into: %{},
        do: {project, if(create, do: {look, create}, else: look)}
  end

  # Whether exOS would run each of the three reads for the agent there.
  defp reads?(ctx, name, project),
    do: Enum.map(@reads, &ExOSPolicy.reads?(ctx.policy, claims(name), &1, project))

  defp finds?(ctx, name),
    do: Enum.map(@reads, &ExOSPolicy.lists?(ctx.policy, claims(name), &1))

  defp claims(name),
    do: %{"principal" => "agent:" <> name, "gateway" => "macus", "target" => "vz-1"}

  # The baseline with these grants for the instance reads, as {operations, projects, approval}.
  defp baseline(reads) do
    update_in(ExOSPolicy.baseline()["grants"], fn [grant, containers] ->
      own =
        for {{operations, projects, approval}, index} <- Enum.with_index(reads) do
          Map.merge(grant, %{
            "id" => "reads-#{index}",
            "operations" => operations,
            "namespaces" => projects,
            "approval" => approval
          })
        end

      own ++ [containers]
    end)
  end

  # Nothing the owner or an agent has changed.
  defp unchanged!(ctx, state) do
    assert access(ctx, ctx.token) == :look_only
    assert token_count(ctx) == ctx.tokens

    assert [{^state, "system:macus"}] =
             run(ctx, fn ->
               for grant <- Repo.all(from g in Grant, where: g.access == "changes") do
                 event =
                   Repo.one!(
                     from e in Event.of(grant),
                       order_by: [desc: e.id],
                       limit: 1,
                       preload: :actor
                   )

                 {grant.current_state, event.actor.key}
               end
             end)
  end

  defp named(body), do: Enum.flat_map(Jason.decode!(body)["grants"], & &1["principals"])

  defp reads, do: for(operation <- @reads, do: {operation, "agents"})

  defp allowed(ctx, name), do: ctx.policy |> ExOSPolicy.allowed("agent:" <> name) |> Enum.sort()

  defp entries(ctx, name) do
    for grant <- ExOSPolicy.document(ctx.policy)["grants"],
        ("agent:" <> name) in grant["principals"],
        do: grant
  end

  defp states(ctx) do
    ctx
    |> run(&Grants.open/0)
    |> Enum.map(&{&1.principal, &1.access, &1.current_state})
    |> Enum.sort()
  end

  # The documents that Macus sent, newest first.
  defp changes(ctx) do
    run(ctx, fn ->
      Repo.all(from g in OwnerGrant, where: g.from_macus, order_by: [desc: g.id])
    end)
  end

  defp token_count(ctx), do: length(run(ctx, &BearerTokens.list/0))

  # Every agent has every project here. `own_projects_test.exs` has agents
  # with different ones.
  defp add(ctx, name, changes, opts \\ []) do
    StoreFixtures.had!(ctx.state, ctx.uid, name)
    run(ctx, fn -> OwnerGrantsDelivery.add(ctx.state, ctx.uid, name, changes, opts) end)
  end

  defp add!(ctx, name, changes, opts \\ []) do
    assert {:ok, token, client} = add(ctx, name, changes, opts)
    {:ok, id, _secret} = Macus.Auth.Token.parse(token)
    {id, client}
  end

  defp complete!(ctx, name, client) do
    id = client.bearer_token.token_id
    run(ctx, fn -> {:ok, _, _} = Agents.complete(ctx.uid, name, id) end)
  end

  defp remove!(ctx, name, id \\ nil),
    do: run(ctx, fn -> {:ok, _} = Agents.remove(ctx.uid, name, id) end)

  defp access(ctx, id) do
    with {:ok, _, access} <- run(ctx, fn -> WorkloadRoutes.access(id, DateTime.utc_now()) end),
         do: access
  end

  defp switch!(ctx, route) do
    for client <- run(ctx, &Agents.list/0),
        do: StoreFixtures.had!(ctx.state, ctx.uid, client.name)

    run(ctx, fn -> {:ok, _} = WorkloadRoutes.change(ctx.uid, route) end)
  end

  # One comparison with exOS, and what came of it.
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

  defp access!(ctx, opts \\ []) do
    defaults = [
      state: ctx.state,
      uid: ctx.uid,
      client: {__MODULE__, :client, [ctx.client]},
      interval_ms: 3_600_000
    ]

    start_supervised!({OwnerGrantsDelivery, Keyword.merge(defaults, opts)})
  end

  # An entry for reads as an earlier store could have left it in exOS.
  defp leftover(name, operations, projects) do
    %{
      "id" => "macus:look:#{name}:0",
      "approval" => "restricted",
      "principals" => ["agent:" <> name],
      "targets" => ["vz-1"],
      "operations" => operations,
      "namespaces" => projects
    }
  end

  defp leftover!(ctx, entries) do
    current = ExOSPolicy.document(ctx.policy)
    document = OwnerGrants.document(%{document: current}, entries, 9, "vz")
    ExOSPolicy.set(ctx.policy, current: document, used: {9, ExOSPolicy.digest(document)})
  end

  # exOS has as many grants as this, most of them not from Macus.
  defp full!(ctx, count) do
    full = at_limit(ExOSPolicy.document(ctx.policy), :grants)
    full = %{full | "grants" => Enum.take(full["grants"], count)}
    ExOSPolicy.set(ctx.policy, current: full, used: {full["revision"], ExOSPolicy.digest(full)})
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

  defp at_limit(base, :bytes), do: full_document(base)

  defp at_limit(base, :grants) do
    more =
      for n <- 1..(256 - length(base["grants"])) do
        %{
          "id" => "reads:#{n}",
          "approval" => "restricted",
          "principals" => ["agent:fixture-#{n}"],
          "targets" => ["vz-1"],
          "operations" => ["incus_instance_get"],
          "namespaces" => ["agents"]
        }
      end

    %{base | "grants" => base["grants"] ++ more}
  end

  # Fill the document with valid agent names. Each list and each name still
  # fits the field limits even when the whole document grows too large.
  defp full_document(base \\ OwnerGrants.document(%{document: nil}, [], 9, "vz")) do
    grants =
      for i <- 1..4 do
        %{
          "id" => "reads:#{i}",
          "approval" => "restricted",
          "targets" => ["vz-1"],
          "operations" => ["incus_instance_get"],
          "namespaces" => ["agents"],
          "principals" => for(n <- 1..256, do: "agent:#{(i - 1) * 256 + n}")
        }
      end

    document = %{base | "grants" => base["grants"] ++ grants}
    remaining = 262_144 - byte_size(OwnerGrants.encode(document))

    padded =
      update_in(grants, [Access.all(), "principals", Access.all()], fn "agent:" <> id = name ->
        extra = if String.to_integer(id) <= rem(remaining, 1024), do: 1, else: 0
        name <> String.duplicate("x", div(remaining, 1024) + extra)
      end)

    %{base | "grants" => base["grants"] ++ padded}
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

  defp requests(_ctx) do
    {:ok, supervisor} = ExUnit.fetch_test_supervisor()

    case List.keyfind(Supervisor.which_children(supervisor), ExOSRouter, 0) do
      {_, pid, _, _} -> ExOSRouter.verified(pid)
      nil -> []
    end
  end

  defp methods(ctx), do: Enum.map(requests(ctx), & &1.method)

  defp flush do
    receive do
      method when is_binary(method) -> [method | flush()]
    after
      0 -> []
    end
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
