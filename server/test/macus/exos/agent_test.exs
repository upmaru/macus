defmodule Macus.ExOS.AgentTest do
  use ExUnit.Case, async: true

  alias Macus.{Configuration, Store}
  alias Macus.ExOS.{Agent, Client, Error, Key}
  alias Macus.ExOS.Client.Response
  alias Macus.Store.{BearerTokens, WorkloadRoutes}
  alias Macus.TestSupport.{ExOSIntake, ExOSRouter, StoreFixtures}

  # Every scope Macus knows, and every one exOS keeps from agents.
  @every_scope Macus.Auth.Token.scopes()
  @never ~w(approvals.decide docker.engine incus.delete incus.exec incus.native ingress.read
            journal.content.read journal.read policy.read policy.write process.run workloads.read
            workspace.read)

  @look ~w(incus.read)
  @look_submit ~w(executions.read executions.submit incus.read)
  @change ~w(incus.read incus.write)
  @change_submit ~w(executions.mutate executions.read executions.submit incus.read incus.write)
  @receipt ~w(executions.read)

  setup do
    root = Path.join(System.tmp_dir!(), "mxa-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    StoreFixtures.start!(state, uid)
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
      "targets" => ["vz-1"],
      "gateways" => [%{"id" => "macus", "keys" => [Key.seed_entry(key)]}]
    }

    intake = start_supervised!({ExOSIntake, submitted: self()})

    router =
      start_supervised!(
        {ExOSRouter,
         path: Configuration.exos_socket(state), seed: seed, handler: ExOSIntake.handler(intake)}
      )

    %{state: state, uid: uid, client: client, router: router}
  end

  describe "the signed scopes" do
    test "are exactly those of the route for each kind of token", ctx do
      before = agent!(ctx, "before", true)
      switch!(ctx, "exos")

      tokens = [
        {agent!(ctx, "look", false), "agent:look", :look_only},
        {before, "agent:before", :look_only},
        {agent!(ctx, "after", true), "agent:after", :changes},
        # Issued by hand, so there is no agent client the owner agreed to.
        {token!(ctx, "ci", @every_scope), "ci", :look_only},
        {token!(ctx, "agent:hand", @every_scope), "agent:hand", :look_only},
        {token!(ctx, "owner", @every_scope), "owner", :look_only},
        {token!(ctx, "writer", ["incus.write"]), "writer", :none},
        {token!(ctx, "host", ["runtime.read", "runtime.write"]), "host", :none}
      ]

      for {token, principal, access} <- tokens do
        assert signed(ctx, token) == expected(access)

        for sent <- sent(ctx, token) do
          assert sent.claims["principal"] == principal
          assert sent.claims["api_version"] == "1"
          assert sent.claims["target"] == "vz-1"
          assert sent.claims["host"] == "macus.internal"
          assert @never -- sent.claims["scopes"] == @never
        end
      end
    end

    test "never include journal.read or a route only the owner may use", ctx do
      switch!(ctx, "exos")

      for token <- [
            agent!(ctx, "claude", true),
            agent!(ctx, "look", false),
            token!(ctx, "owner", @every_scope),
            token!(ctx, "agent:other", @every_scope),
            token!(ctx, "ci", @every_scope),
            token!(ctx, "host", ["runtime.read"])
          ] do
        for {method, path} <- [
              {"GET", "/journal"},
              {"GET", "/journal/1/content"},
              {"GET", "/journal/checkpoint"},
              {"POST", "/executions/019b4a5e-0000-7000-8000-000000000001/approvals"},
              {"GET", "/policy"},
              {"PUT", "/policy/owner-grants"},
              {"GET", "/admission"},
              {"GET", "/activity"},
              {"GET", "/executions/"},
              {"PUT", "/executions"},
              {"DELETE", "/executions/abc"},
              {"GET", "/executions/abc/journal"},
              {"GET", "/executions/../journal"},
              {"GET", "/executions/abc/events/1"},
              {"GET", "/executions/abc\n"},
              {"POST", "/catalog"},
              {"GET", "/catalog/search"},
              {"GET", "/catalog/"},
              {"GET", "/1.0/instances"}
            ] do
          assert {path, request(ctx, token, method, path)} == {path, refused(:not_permitted)}
        end

        for topic <- [
              "activity:other",
              "workloads:vz-1",
              "journal:vz-1",
              "executions:",
              "activity"
            ] do
          assert {topic, Agent.join(ctx.client, ctx.state, token, topic)} ==
                   {topic, refused(:not_permitted)}
        end
      end

      assert ExOSRouter.requests(ctx.router) == []
    end

    test "for a join are those that show only the caller's own executions", ctx do
      switch!(ctx, "exos")

      for {name, changes} <- [{"look", false}, {"change", true}],
          token = agent!(ctx, name, changes),
          topic <- ["activity:vz-1", "executions:abc"] do
        assert Agent.join(ctx.client, ctx.state, token, topic) ==
                 {:ok, %{principal: "agent:#{name}", scopes: @receipt, api_version: "1"}}
      end

      token = token!(ctx, "host", ["runtime.read"])
      assert Agent.join(ctx.client, ctx.state, token, "activity:vz-1") == refused(:not_permitted)
    end

    test "keep the signed query and drop headers and fields the caller made up", ctx do
      switch!(ctx, "exos")
      token = agent!(ctx, "claude", false)

      request = %{
        method: "GET",
        path: "/executions/abc/events?after=17",
        api: :incus,
        lifetime_ms: 300_000,
        headers: [{"exos-principal", "macus:owner"}]
      }

      assert {:ok, %Response{status: 200}} =
               Agent.request(ctx.client, ctx.state, token, request, timeout_ms: 5_000)

      assert [%{claims: claims, raw: raw}] = ExOSRouter.requests(ctx.router) |> with_claims()
      assert claims["path"] == "/executions/abc/events?after=17"
      assert claims["host"] == "macus.internal"
      assert claims["deadline"] - claims["issued_at"] <= 5_000
      refute raw =~ "macus:owner"
    end
  end

  describe "nothing is signed" do
    test "while agents use the direct path, before a switch and after a rollback", ctx do
      token = agent!(ctx, "claude", true)
      assert signed(ctx, token) == expected(:none)

      switch!(ctx, "exos")
      switch!(ctx, "direct")

      for token <- [token, agent!(ctx, "codex", true)],
          do: assert(signed(ctx, token) == expected(:none))

      assert ExOSRouter.requests(ctx.router) == []
    end

    test "for a token that is revoked, replaced, removed or expired", ctx do
      switch!(ctx, "exos")
      revoked = token!(ctx, "ci", ["incus.read"])
      replaced = agent!(ctx, "claude", true)
      current = agent!(ctx, "claude", false)
      removed = agent!(ctx, "codex", true)
      past = DateTime.add(DateTime.utc_now(), -7_200)

      expired =
        agent!(ctx, "old", true, now: past, expires_at: DateTime.add(past, 3_600))

      for token <- [revoked, replaced, removed],
          do: assert({:ok, _} = request(ctx, token, "GET", "/catalog"))

      sent = length(ExOSRouter.requests(ctx.router))

      run(ctx, fn ->
        {:ok, _, false} = BearerTokens.revoke(ctx.uid, revoked)
        {:ok, _, [_]} = Macus.Access.Agents.complete(ctx.uid, "claude", current)
        {:ok, [_]} = Macus.Access.Agents.remove(ctx.uid, "codex")
      end)

      for token <- [revoked, replaced, removed, expired, "unknown"] do
        assert request(ctx, token, "GET", "/catalog") == refused(:not_permitted)

        assert Agent.join(ctx.client, ctx.state, token, "activity:vz-1") ==
                 refused(:not_permitted)
      end

      # The new token may only look, and exOS still has the grant for changes.
      assert request(ctx, current, "GET", "/catalog") == refused(:not_permitted)
      assert length(ExOSRouter.requests(ctx.router)) == sent
      StoreFixtures.withdrawn!(ctx.state)
      assert {:ok, _} = request(ctx, current, "GET", "/catalog")
    end

    test "for another target", ctx do
      switch!(ctx, "exos")
      token = agent!(ctx, "claude", true)

      for target <- ["vz-2", "", "VZ-1"] do
        assert request(ctx, token, "POST", "/executions", target_id: target) ==
                 refused(:other_target)
      end

      assert ExOSRouter.requests(ctx.router) == []
      assert {:ok, _} = request(ctx, token, "GET", "/catalog", target_id: "vz-1")
    end

    test "for a bearer credential with the owner's principal", ctx do
      switch!(ctx, "exos")
      assert Agent.owner_principal() == "macus:owner"

      run(ctx, fn ->
        assert {:error, _} = BearerTokens.issue(ctx.uid, "macus:owner", ["incus.read"])
      end)

      # A record that no part of Macus can write.
      token = token!(ctx, "forged", @every_scope)

      run(ctx, fn ->
        BearerTokens.get(token)
        |> Ecto.Changeset.change(principal: "macus:owner")
        |> Macus.Repo.update!()
      end)

      assert signed(ctx, token) == expected(:none)
    end

    test "without the store", ctx do
      switch!(ctx, "exos")
      token = agent!(ctx, "claude", true)
      :ok = stop_supervised({Macus.Repo, Configuration.gateway_dir(ctx.state)})
      assert request(ctx, token, "GET", "/catalog") == refused(:not_permitted)
      assert ExOSRouter.requests(ctx.router) == []
    end
  end

  test "exOS refuses each write submitted with the scopes of a look-only token", ctx do
    before = agent!(ctx, "before", true)
    switch!(ctx, "exos")

    for token <- [before, agent!(ctx, "look", false), token!(ctx, "ci", @every_scope)] do
      for operation <- ~w(incus_instance_create incus_instance_exec incus_instance_state_update
                          incus_instance_update incus_instance_delete) do
        assert {operation, 403} == {operation, submit(ctx, token, operation)}
      end

      assert submit(ctx, token, "incus_instance_list") == 202
      assert_received {:submitted, "incus_instance_list"}
      refute_received {:submitted, _}
    end

    after_switch = agent!(ctx, "after", true)
    assert submit(ctx, after_switch, "incus_instance_create") == 202
    assert_received {:submitted, "incus_instance_create"}
    assert submit(ctx, after_switch, "incus_instance_exec") == 403
  end

  test "only a submission that can wait for the owner outlives the call", ctx do
    switch!(ctx, "exos")
    look = agent!(ctx, "look", false)
    change = agent!(ctx, "change", true)

    for {token, method, path, own?} <- [
          {change, "POST", "/executions", true},
          {change, "POST", "/catalog/search", false},
          {change, "GET", "/executions/abc", false},
          {look, "POST", "/executions", false}
        ] do
      assert {:ok, _} = request(ctx, token, method, path, timeout_ms: 5_000)
      %{claims: claims} = ExOSRouter.requests(ctx.router) |> with_claims() |> List.last()
      lifetime = claims["deadline"] - claims["issued_at"]
      if own?, do: assert(lifetime == 300_000), else: assert(lifetime in 1..5_000)
    end
  end

  # What a token gets: the scopes signed for each route of the table.
  defp expected(:none), do: expected(nil, nil, nil)
  defp expected(:look_only), do: expected(@look, @look_submit, @receipt)
  defp expected(:changes), do: expected(@change, @change_submit, @receipt)

  defp expected(catalog, submission, receipt) do
    [
      {"GET", "/catalog", catalog},
      {"POST", "/catalog/search", catalog},
      {"POST", "/executions", submission},
      {"GET", "/executions", receipt},
      {"GET", "/executions?next=XCP.a-b_c", receipt},
      {"GET", "/executions/0193-ab_c", receipt},
      {"GET", "/executions/0193-ab_c/events", receipt}
    ]
  end

  defp signed(ctx, token) do
    for {method, path, _} <- expected(:none) do
      before = length(ExOSRouter.requests(ctx.router))
      answer = request(ctx, token, method, path)

      case ExOSRouter.requests(ctx.router) |> with_claims() |> Enum.drop(before) do
        [%{claims: claims}] ->
          {method, path, claims["scopes"]}

        [] ->
          assert answer == refused(:not_permitted)
          {method, path, nil}
      end
    end
  end

  # The last requests that reached exOS for the token.
  defp sent(ctx, token) do
    principal = run(ctx, fn -> BearerTokens.get(token).principal end)

    for request <- ExOSRouter.requests(ctx.router) |> with_claims(),
        request.claims["principal"] == principal,
        do: request
  end

  defp with_claims(requests) do
    for %{raw: raw} = request <- requests do
      [_, payload] = Regex.run(~r/exos-assertion: v1\.([^.]+)\./, raw)
      claims = payload |> Base.url_decode64!(padding: false) |> Jason.decode!()
      Map.put(request, :claims, claims)
    end
  end

  defp submit(ctx, token, operation) do
    {:ok, %Response{status: status}} = request(ctx, token, "POST", "/executions", [], operation)
    status
  end

  defp request(ctx, token, method, path, opts \\ [], operation \\ "incus_instance_list") do
    request = %{
      method: method,
      path: path,
      body: if(method == "POST", do: body(operation), else: "")
    }

    Agent.request(ctx.client, ctx.state, token, request, opts)
  end

  defp body(operation) do
    random = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

    step = %{
      "step_id" => "1",
      "operation_id" => operation,
      "contract_version" => "1",
      "input" => if(operation == "incus_instance_create", do: %{"project" => "agents"}, else: %{})
    }

    Jason.encode!(%{"dispatch_id" => random, "nonce" => random, "steps" => [step]})
  end

  defp refused(code), do: {:error, %Error{code: code, outcome: :not_sent}}

  defp agent!(ctx, name, changes, opts \\ []) do
    if changes and run(ctx, &WorkloadRoutes.current/0) == "exos",
      do: StoreFixtures.agreed!(ctx.state, ctx.uid, name)

    run(ctx, fn ->
      {:ok, _token, client} = Macus.Access.Agents.add(ctx.uid, name, changes, opts)
      client.bearer_token.token_id
    end)
  end

  defp token!(ctx, "agent:" <> name, scopes) do
    run(ctx, fn ->
      {:ok, _, record} = BearerTokens.issue_agent(ctx.uid, name, scopes, [])
      record.token_id
    end)
  end

  defp token!(ctx, principal, scopes) do
    run(ctx, fn ->
      {:ok, _, record} = BearerTokens.issue(ctx.uid, principal, scopes)
      record.token_id
    end)
  end

  defp switch!(ctx, route),
    do: run(ctx, fn -> {:ok, _} = WorkloadRoutes.change(ctx.uid, route) end)

  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
