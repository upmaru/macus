defmodule MacusWeb.MCPExOSTest do
  @moduledoc """
  Agents on `/mcp` with a real token, on both routes. exOS is the fixture of
  `Macus.TestSupport.ExOSIntake`; no real exOS is involved.
  """

  # The index, the verifier's state and the backends are global.
  use ExUnit.Case, async: false

  alias Macus.{Configuration, Store}
  alias Macus.Access.{Agents, Grants, Members, Projects, Request, Requests}
  alias Macus.ExOS.{Client, Executions, Identity, Key, ReaderKey, SeedDelivery}
  alias Macus.MCP.{CallLimit, IncusHost}
  alias Macus.Store.{BearerTokens, DispatchSecret, Event, ExOSAccess, RouteGate, WorkloadRoutes}

  alias Macus.TestSupport.{
    AccessProgram,
    AuthFixtures,
    BaselineAppliance,
    DexFixtures,
    ExOSIntake,
    ExOSPolicy,
    ExOSRouter,
    HTTPFixture,
    StoreFixtures
  }

  alias Opsmaru.Incus.Operations.{Composite, Native}

  @version "2026-07-28"
  @reads ~w(incus_instance_get incus_instance_list incus_instance_state_get)
  @create "incus_instance_create"
  @request "macus_project_request"
  @unsent "Another call with this idempotency_key may have been. Repeat this call"
  @submit ~w(executions.read executions.submit incus.read)

  setup_all do
    dir = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(dir) end)
    documents = [Composite.openapi(), Native.openapi()]
    cassette = DexFixtures.cassette!(dir, "opsmaru_incus", "0.2.0", documents)
    start_supervised!({TamaDEX.Index, path: :memory, name: Macus.Dex.Index})
    {:ok, _} = TamaDEX.import(Macus.Dex.Index, cassette.path, sha256: cassette.sha256)
    macus = Macus.Dex.RuntimeDocument.document()
    {:ok, _} = TamaDEX.load(Macus.Dex.Index, macus, cassette: "macus")
    :ok
  end

  setup do
    root = Path.join("/private/tmp", "mx-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {dir, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(dir, uid)
    AuthFixtures.store!(dir, [])
    {:ok, state} = Configuration.new(dir)
    {:ok, key} = Key.create(state, uid)

    names = [gateway: "macus", audience: "vz", target: "vz-1", domain: "macus.internal"]
    {:ok, client} = Client.new(state, uid, [key: key] ++ names)

    put_env(Macus.MCP.ExOS, client: {__MODULE__, :client, [client]})

    # Tells the test whenever one of Macus's own executors reaches for Incus.
    put_env(IncusHost,
      owner_uid: uid,
      owner_key: Macus.Auth.owner_key(uid),
      ready: {__MODULE__, :incus_reached, [self()]}
    )

    seed = %{
      "version" => 1,
      "host_id" => "vz",
      "domain" => "macus.internal",
      "targets" => ["vz", "vz-1"],
      "gateways" => [%{"id" => "macus", "keys" => [Key.seed_entry(key)]}]
    }

    intake = start_supervised!(ExOSIntake)
    ctx = %{state: state, uid: uid, intake: intake, seed: seed}
    Map.put(ctx, :router, router!(ctx, ExOSIntake.handler(intake)))
  end

  def client(client), do: {:ok, client}

  def incus_reached(test) do
    send(test, :incus_reached)
    false
  end

  describe "an installed Macus" do
    test "keeps every agent on today's path, with exOS running and configured", ctx do
      # The route of a new store. Only the owner's switch changes it, which is refused.
      assert run(ctx, &WorkloadRoutes.current/0) == "direct"

      for {name, changes} <- [{"look", false}, {"change", true}],
          token = agent!(ctx, name, changes) do
        tools = tools(token)

        for {tool, definition} <- [
              {"search", TamaDEX.MCP.search_tool()},
              {"execute", TamaDEX.MCP.execute_tool()}
            ] do
          assert tools[tool]["description"] == definition.description
          assert tools[tool]["inputSchema"] == definition.input_schema
          assert tools[tool]["outputSchema"] == definition.output_schema
        end

        # The operations and texts of Macus's own index, which exOS does not have.
        found = search(token, %{"query" => "instance", "limit" => 20})
        assert Map.keys(found) == ["results", "truncated"]
        assert @reads -- ids(found) == []
        assert Enum.all?(found["results"], &(&1["summary"] != ""))

        # What only an agent on exOS can ask for.
        refute @request in ids(search(token, %{"query" => "project", "limit" => 20}))
        answer = execute(token, @request, %{"repository" => "upmaru/macus"})
        assert %{"error" => %{"kind" => "not_found", "dispatched" => false}} = answer

        for operation <- @reads do
          input = if operation == "incus_instance_list", do: %{}, else: %{"name" => "web"}

          assert %{"operation_error" => %{"error" => %{"kind" => "host_not_ready"}}} =
                   execute(token, operation, input)

          assert_received :incus_reached
        end
      end

      assert ExOSRouter.requests(ctx.router) == []
    end

    test "returns to today's path after a rollback", ctx do
      switch!(ctx, "exos")
      switch!(ctx, "direct")
      token = agent!(ctx, "look", false)
      assert %{"operation_error" => _} = execute(token, "incus_instance_list", %{})
      assert_received :incus_reached
      refute Map.has_key?(search(token, %{"query" => "instance"}), "unavailable")
      assert ExOSRouter.requests(ctx.router) == []
    end
  end

  describe "after a rollback" do
    setup ctx do
      Map.put(ctx, :calls, [
        call("incus_instance_list", %{}),
        call("incus_instance_state_update", %{"name" => "web", "action" => "stop"}),
        call("incus_instance_exec", %{"instance" => "web", "command" => ["true"]}),
        call("incus_instance_delete", %{"name" => "web", "confirm" => "web"}),
        call("incus_native_get_profile_names", %{}),
        # Whatever the index holds under another name.
        %{"cassette" => "other", "operation_id" => "incus_instance_list", "input" => %{}}
      ])
    end

    test "a token from before it reaches no instance, by any operation", ctx do
      every = ~w(runtime.read incus.read incus.write incus.exec incus.delete incus.native.read)
      early = agent!(ctx, "early", true)
      uncounted = token!(ctx, "ci", every)

      run(ctx, fn ->
        Macus.Repo.query!("UPDATE bearer_tokens SET route_count = NULL WHERE principal = 'ci'")
      end)

      by_hand = token!(ctx, "ci-2", every)

      # Each of these runs on the direct route before there was a switch.
      for token <- [uncounted, by_hand], call <- Enum.drop(ctx.calls, -1) do
        assert %{"operation_error" => _} = tool("execute", call, token)
        assert_received :incus_reached
      end

      switch!(ctx, "exos")
      through = agent!(ctx, "through", true)
      switch!(ctx, "direct")

      for {name, token} <- [early: early, through: through, ci: uncounted, ci: by_hand] do
        for call <- ctx.calls, do: assert(ended?(tool("execute", call, token), name))

        # The operation that Macus runs itself, alone and as a batch.
        host = %{"cassette" => "macus", "operation_id" => "macus_runtime_status", "input" => %{}}
        assert not_ended?(tool("execute", host, token))

        # One other step is enough to refuse them all, wherever it stands.
        for steps <- [[host, hd(ctx.calls)], [hd(ctx.calls), host], tl(ctx.calls)] do
          assert ended?(tool("execute", %{"steps" => steps}, token), name)
        end

        # A search only describes, so that the agent finds out what to do.
        assert "incus_instance_list" in ids(
                 search(token, %{"query" => "instance", "limit" => 20})
               )
      end

      refute_received :incus_reached
      assert ExOSRouter.requests(ctx.router) == []
    end

    test "an agent works again once it is connected again, until the next one", ctx do
      list = hd(ctx.calls)
      switch!(ctx, "exos")
      old = agent!(ctx, "claude", false)
      switch!(ctx, "direct")
      assert ended?(tool("execute", list, old), :claude)

      new = agent!(ctx, "claude", false)
      assert not_ended?(tool("execute", list, new))
      assert_received :incus_reached
      assert ended?(tool("execute", list, old), :claude)

      switch!(ctx, "exos")
      switch!(ctx, "direct")
      for token <- [old, new], do: assert(ended?(tool("execute", list, token), :claude))
      refute_received :incus_reached
      assert ExOSRouter.requests(ctx.router) == []
    end

    test "a verifier that names no token gives no access either", ctx do
      put_env(Macus.MCP.Authorization, verifier: {__MODULE__, :verify, []})
      # It gets as far as the executor.
      assert %{"dispatched" => true} = execute("any", "incus_instance_list", %{})
      switch!(ctx, "exos")
      switch!(ctx, "direct")
      assert ended?(execute("any", "incus_instance_list", %{}), :ci)
      refute_received :incus_reached
    end
  end

  test "without a switch a token without a count works as before", ctx do
    token = token!(ctx, "ci", ["incus.read"])
    counted = token!(ctx, "ci-2", ["incus.read"])

    run(ctx, fn ->
      Macus.Repo.query!("UPDATE bearer_tokens SET route_count = NULL WHERE principal = 'ci'")
    end)

    for token <- [token, counted] do
      assert not_ended?(execute(token, "incus_instance_list", %{}))
      assert_received :incus_reached
    end
  end

  defp ended?(%{"error" => error}, name) do
    how =
      if name == :ci,
        do: "issue a new token: macus server token issue",
        else: "connect this agent again: macus mcp client add #{name}"

    message = "This token's access to instances has ended. The owner has to " <> how
    assert byte_size(message) <= 256
    details = %{"code" => "access_ended"}
    refusal = %{"kind" => "not_found", "dispatched" => false}
    error == Map.merge(refusal, %{"message" => message, "details" => details})
  end

  defp ended?(_answer, _name), do: false

  defp not_ended?(answer), do: get_in(answer, ["error", "details", "code"]) != "access_ended"

  describe "both servers" do
    test "differ only in the search description and one optional field of its answer", ctx do
      token = agent!(ctx, "look", false)
      direct = {rpc("server/discover", %{}, token), tools(token)}
      switch!(ctx, "exos")
      {discovered, tools} = {rpc("server/discover", %{}, token), tools(token)}

      assert discovered == elem(direct, 0)

      field = ["search", "outputSchema", "oneOf", Access.at(0), "properties", "unavailable"]
      assert {%{"type" => "array"}, rest} = pop_in(tools, field)

      # An agent reads exOS's limits before it meets them.
      today = elem(direct, 1)["search"]["description"]
      limits = String.replace_prefix(rest["search"]["description"], today, "")

      for limit <- [
            "1 to 16 words",
            "256 bytes",
            "no tags",
            "10 results",
            "If truncated is true",
            "schema_omitted"
          ],
          do: assert(limits =~ limit)

      assert put_in(rest, ["search", "description"], today) == elem(direct, 1)
      assert Macus.MCP.ExOSServer.version() == Macus.MCP.Server.version()
    end
  end

  describe "search through exOS" do
    setup :exos

    test "returns host results first, then exOS's own contracts in its order", ctx do
      token = both!(ctx)
      found = search(token, %{"query" => "status", "limit" => 20})
      assert "macus_runtime_status" in ids(found)

      found = search(token, %{"query" => "instance", "limit" => 20})
      assert Enum.drop_while(found["results"], &(&1["source"] == "macus")) |> ids() == @reads

      list = Enum.find(found["results"], &(&1["operation_id"] == "incus_instance_list"))
      assert %{"cassette" => "opsmaru_incus", "source" => "opsmaru_incus"} = list
      assert %{"scopes" => ["incus.read"], "destructive" => false, "summary" => ""} = list
      assert list["input_schema"]["properties"]["project"]
      # exOS's text, which Macus's own index does not have.
      assert list["description"] =~ "with contract version 1"
      refute Map.has_key?(found, "unavailable")
      refute_received :incus_reached
    end

    test "asks each time, signed for the token, and shows only what Macus forwards", ctx do
      # exOS also offers this caller a create and a sample of the host.
      token = agent!(ctx, "change", true)
      search(token, %{"query" => "instance", "limit" => 1, "include_schemas" => false})
      ExOSIntake.withdraw(ctx.intake, "incus_instance_get")
      found = search(token, %{"query" => "instance", "source" => "opsmaru_incus"})
      assert ids(found) == [@create | @reads] -- ["incus_instance_get"]

      assert [first, second] = requests(ctx)

      for request <- [first, second] do
        assert {"POST", "/catalog/search"} = {request.method, request.path}
        assert request.claims["principal"] == "agent:change"
        assert request.claims["scopes"] == ["incus.read", "incus.write"]
        assert %{"query" => "instance", "limit" => 10, "nonce" => _} = Jason.decode!(request.body)
      end

      refute Jason.decode!(first.body)["nonce"] == Jason.decode!(second.body)["nonce"]
    end

    test "gives each source the caller's limit, and says when there is more", ctx do
      token = both!(ctx)
      found = search(token, %{"query" => "instance", "limit" => 2, "include_schemas" => false})
      exos = Enum.filter(found["results"], &(&1["source"] == "opsmaru_incus"))
      assert length(exos) == 2 and found["truncated"]
      refute Enum.any?(exos, &Map.has_key?(&1, "input_schema"))
      assert %{"truncated" => false} = search(token, %{"query" => "instance list", "limit" => 3})
    end

    test "asks exOS only for what it can have", ctx do
      token = both!(ctx)

      for filter <- [%{"cassette" => "macus"}, %{"source" => "macus"}, %{"cassette" => "other"}],
          do:
            refute(Map.has_key?(search(token, Map.put(filter, "query", "status")), "unavailable"))

      host = token!(ctx, "host", ["runtime.read"])
      found = search(host, %{"query" => "status"})
      assert "macus_runtime_status" in ids(found)
      refute Map.has_key?(found, "unavailable")
      assert ExOSRouter.requests(ctx.router) == []

      # Macus's own copy of the Incus operations is not an answer.
      found = search(token, %{"cassette" => "opsmaru_incus", "query" => "status"})
      assert found == %{"results" => [], "truncated" => false}

      # A token without instance access hears nothing of an exOS that is away.
      put_env(Macus.MCP.ExOS, [])
      refute Map.has_key?(search(host, %{"query" => "status"}), "unavailable")
    end

    test "says when exOS cannot take the search, and still returns host results", ctx do
      token = both!(ctx)

      for {arguments, code} <- [
            {%{}, "invalid_search"},
            {%{"tags" => ["runtime"]}, "unsupported_filter"},
            {%{"query" => String.duplicate("status ", 17)}, "invalid_search"},
            {%{"query" => String.duplicate("s", 257)}, "invalid_search"}
          ] do
        assert %{"results" => results, "unavailable" => [reason]} = search(token, arguments)
        assert %{"source" => "opsmaru_incus", "code" => ^code, "message" => message} = reason
        if code == "invalid_search", do: assert(message =~ "1 to 16 words and at most 256 bytes")
        assert Enum.all?(results, &(&1["source"] == "macus"))
      end

      assert %{"results" => [_ | _]} = search(token, %{})
      # Only the two that exOS itself refuses were sent.
      assert length(ExOSRouter.requests(ctx.router)) == 2
    end

    test "returns host results and names exOS when it is away or answers badly", ctx do
      token = both!(ctx)
      hit = %{"operation_id" => "incus_instance_list", "description" => 1}

      for {handler, reason} <- [
            {fn _ -> ExOSIntake.refuse(503, "exos_unavailable", "core is away") end, nil},
            {fn _ -> ExOSIntake.refuse(503, "catalog_unavailable", "later") end,
             "catalog_unavailable"},
            {fn _ -> :close end, nil},
            {fn _ -> {200, [], "not JSON"} end, "invalid_response"},
            {fn _ -> {200, [], Jason.encode!(%{results: [hit], truncated: false})} end,
             "invalid_response"},
            {:stopped, nil}
          ] do
        :ok = stop_supervised(ExOSRouter)
        if handler != :stopped, do: router!(ctx, handler)

        assert %{"results" => results, "unavailable" => [entry]} =
                 search(token, %{"query" => "status"})

        assert "macus_runtime_status" in Enum.map(results, & &1["operation_id"])
        assert %{"code" => "exos_unavailable", "source" => "opsmaru_incus"} = entry
        assert entry["reason"] == reason
      end

      refute_received :incus_reached
    end

    test "keeps the limits of an answer when both sources are joined", ctx do
      token = both!(ctx)
      host = ids(search(token, %{"cassette" => "macus", "query" => "status"}))
      assert host != []

      hits = fn fields ->
        for id <- @reads do
          Map.merge(
            %{
              "operation_id" => id,
              "description" => "reads",
              "input_schema" => %{"type" => "object"},
              "permissions" => ["incus.read"],
              "effects" => "read"
            },
            fields
          )
        end
      end

      ask = fn fields ->
        :ok = stop_supervised(ExOSRouter)
        answer = Jason.encode!(%{results: hits.(fields), truncated: false})
        router!(ctx, fn _ -> {200, [], answer} end)
        found = search(token, %{"query" => "status"})
        assert byte_size(Jason.encode!(found)) <= 65_536
        # The host's results are never the ones to go.
        assert List.starts_with?(host ++ @reads, ids(found))
        assert List.starts_with?(ids(found), host)
        {found["truncated"], Enum.drop(found["results"], length(host))}
      end

      # A description and its usage are one text, cut at 1024 characters.
      for {usage, cut} <- [{1017, false}, {1018, true}] do
        assert {false, results} = ask.(%{"usage" => String.duplicate("é", usage)})

        for result <- results do
          assert String.length(result["description"]) == 1024
          assert result["description_truncated"] == cut
        end
      end

      # Schemas go first, from the end.
      schema = %{"type" => "object", "description" => String.duplicate("s", 25_000)}
      assert {false, [first, second, third]} = ask.(%{"input_schema" => schema})
      assert first["input_schema"] == schema and second["input_schema"] == schema
      assert third["schema_omitted"] and not Map.has_key?(third, "input_schema")

      # Then results.
      permissions = ["incus.read", String.duplicate("p", 25_000)]
      assert {true, [first, second]} = ask.(%{"permissions" => permissions})
      assert first["schema_omitted"] and second["schema_omitted"]

      # The advice in the tool's description gets a schema that did not fit.
      :ok = stop_supervised(ExOSRouter)
      list = Enum.find(hits.(%{"input_schema" => schema}), &(&1["operation_id"] =~ "list"))
      router!(ctx, fn _ -> {200, [], Jason.encode!(%{results: [list], truncated: false})} end)
      found = search(token, %{"query" => "incus_instance_list", "limit" => 1})
      assert List.last(found["results"])["input_schema"] == schema
    end

    test "does not wait longer than a call for exOS", ctx do
      put_env(CallLimit, call_ms: 300)
      :ok = stop_supervised(ExOSRouter)
      router!(ctx, fn _ -> Process.sleep(:infinity) end)

      token = both!(ctx)
      started = System.monotonic_time(:millisecond)

      assert %{"unavailable" => [%{"code" => "exos_unavailable", "reason" => "timeout"}]} =
               search(token, %{"query" => "status"})

      # A search may otherwise wait ten seconds.
      assert System.monotonic_time(:millisecond) - started < 8_000
    end
  end

  describe "a read through exOS" do
    setup :exos

    test "returns exOS's result for each of the three, submitted once", ctx do
      test = self()

      ExOSIntake.set(ctx.intake,
        run: fn operation, input ->
          send(test, {:ran, operation, input})
          {:ok, %{"from" => operation, "omitted" => ["environment.DB_PASSWORD"]}}
        end
      )

      token = agent!(ctx, "look", false)

      for operation <- @reads do
        input =
          if operation == "incus_instance_list", do: %{"limit" => 5}, else: %{"name" => "web"}

        assert execute(token, operation, input) == %{
                 "cassette" => "opsmaru_incus",
                 "source" => "opsmaru_incus",
                 "operation_id" => operation,
                 "result" => %{"from" => operation, "omitted" => ["environment.DB_PASSWORD"]}
               }

        expected = Map.put(input, "project", "agents")
        assert_received {:ran, ^operation, ^expected}
      end

      assert [_, first, _, second, _, third] = requests(ctx)

      for request <- [first, second, third] do
        assert {"POST", "/executions"} = {request.method, request.path}

        assert %{"principal" => "agent:look", "api_version" => "1", "scopes" => @submit} =
                 request.claims

        assert %{"steps" => [%{"contract_version" => "1"}]} = Jason.decode!(request.body)
      end

      bodies = Enum.map([first, second, third], &Jason.decode!(&1.body))
      assert bodies |> Enum.uniq_by(& &1["dispatch_id"]) |> length() == 3
      assert bodies |> Enum.uniq_by(& &1["nonce"]) |> length() == 3
      refute_received :incus_reached
    end

    test "is not sent for any other operation, whatever the token may do", ctx do
      look = agent!(ctx, "look", false)
      change = agent!(ctx, "change", true)
      native = Native.openapi()["paths"] |> Map.values() |> hd() |> Map.values() |> hd()

      for token <- [look, change],
          operation <-
            ~w(incus_instance_exec incus_instance_state_update
               incus_instance_update incus_instance_delete incus_server_get system.sample) ++
              [native["operationId"]] do
        assert %{"error" => %{"kind" => "not_found", "dispatched" => false}} =
                 execute(token, operation, %{"name" => "web"})
      end

      batch = %{"steps" => [call("incus_instance_list", %{}), call("incus_instance_get", %{})]}

      assert %{"error" => %{"kind" => "not_batchable", "dispatched" => false}} =
               tool("execute", batch, look)

      assert ExOSRouter.requests(ctx.router) == []
      refute_received :incus_reached
    end

    test "is not sent for another target or with a key", ctx do
      token = agent!(ctx, "look", false)

      for input <- [%{"target_id" => "vz-2"}, %{"target_id" => 1}, %{"idempotency_key" => "k"}] do
        assert %{"error" => %{"kind" => "invalid_input", "dispatched" => false}} =
                 execute(token, "incus_instance_list", input)
      end

      assert ExOSRouter.requests(ctx.router) == []
      assert %{"result" => _} = execute(token, "incus_instance_list", %{"target_id" => "vz-1"})
      assert %{input: input} = List.last(ExOSIntake.submissions(ctx.intake))
      assert input == %{}
    end

    test "is not submitted when exOS does not offer it to the caller", ctx do
      ExOSIntake.withdraw(ctx.intake, "incus_instance_list")

      assert %{"error" => %{"kind" => "not_found", "dispatched" => false}} =
               execute(agent!(ctx, "look", false), "incus_instance_list", %{})

      host = token!(ctx, "host", ["runtime.read"])

      assert %{"error" => %{"kind" => "not_found", "dispatched" => false}} =
               execute(host, "incus_instance_get", %{"name" => "web"})

      assert [%{path: "/catalog"}] = requests(ctx)
    end

    test "reports exOS's refusals and failures in exOS's words", ctx do
      token = agent!(ctx, "look", false)

      for {run, input, kind, stage} <- [
            {{:ok, %{}}, %{"project" => "private"}, "unavailable", "denied"},
            {{:ok, %{}}, %{"other" => 1}, "invalid_input", "denied"},
            {{:error, "not_found"}, %{}, "not_found", "failed"},
            {{:ok, %{"x" => String.duplicate("x", 262_144)}}, %{}, "result_too_large", "failed"}
          ] do
        ExOSIntake.set(ctx.intake, run: fn _, _ -> run end)

        assert %{"operation_error" => %{"error" => error}, "dispatched" => true} =
                 execute(token, "incus_instance_list", input)

        assert %{"kind" => ^kind, "message" => _, "governance" => governance} = error
        assert %{"execution_id" => _, "stage" => ^stage, "target_id" => "vz-1"} = governance
      end

      # Whatever else exOS says reaches the agent, such as the projects.
      ExOSIntake.set(ctx.intake, projects: ["agents", "lab"])

      assert %{"operation_error" => %{"error" => error}} =
               execute(token, "incus_instance_list", %{})

      assert %{"kind" => "project_required", "details" => %{"projects" => ["agents", "lab"]}} =
               error
    end

    test "whose answer is lost is reported as such and never sent again", ctx do
      ExOSIntake.set(ctx.intake, answer: :lost, submitted: self())
      token = agent!(ctx, "look", false)

      assert %{"error" => error} = execute(token, "incus_instance_list", %{})
      assert %{"kind" => "dispatch_failed", "dispatched" => true} = error
      assert error["message"] =~ "Nothing was changed, and calling again is safe."
      assert_received {:submitted, "incus_instance_list"}
      refute_received {:submitted, _}
      # Nor the same submission again, which exOS would recognize.
      assert Enum.count(ExOSRouter.requests(ctx.router), &(&1.path == "/executions")) == 1

      # The agent's next call is a new submission.
      ExOSIntake.set(ctx.intake, answer: :whole)
      assert %{"result" => _} = execute(token, "incus_instance_list", %{})
      assert length(ExOSIntake.submissions(ctx.intake)) == 2
      refute_received :incus_reached
    end

    test "that ends later is waited for, and its lost data is not claimed", ctx do
      ExOSIntake.set(ctx.intake, answer: {:late, 2})
      token = agent!(ctx, "look", false)

      assert %{"error" => error} = execute(token, "incus_instance_list", %{})
      assert %{"kind" => "dispatch_failed", "dispatched" => true, "details" => details} = error

      assert %{"code" => "result_not_kept", "execution" => %{"stage" => "succeeded"} = seen} =
               details

      id = seen["execution_id"]

      assert ["/catalog", "/executions", status, status, status] =
               Enum.map(requests(ctx), & &1.path)

      assert status == "/executions/" <> id
      assert List.last(requests(ctx)).claims["scopes"] == ["executions.read"]
      assert [_] = ExOSIntake.submissions(ctx.intake)

      ExOSIntake.set(ctx.intake, answer: {:late, 1}, run: fn _, _ -> {:error, "unavailable"} end)

      assert %{"operation_error" => %{"error" => %{"kind" => "unavailable"}}} =
               execute(token, "incus_instance_list", %{})
    end

    test "that has not ended with the call names its execution", ctx do
      ExOSIntake.set(ctx.intake, answer: {:late, 1_000_000})
      token = agent!(ctx, "look", false)

      assert %{"error" => %{"dispatched" => true, "details" => details}} =
               ended_by_limit(ctx, token, "/executions/")

      assert %{"code" => "not_finished", "execution" => %{"stage" => "running"}} = details
    end

    test "names its execution when no question about its status is answered", ctx do
      ExOSIntake.set(ctx.intake, answer: {:late, 1_000_000})
      token = agent!(ctx, "look", false)
      intake = ExOSIntake.handler(ctx.intake)

      ctx =
        with_router(ctx, fn
          %{path: "/executions/" <> _} -> Process.sleep(:infinity)
          request -> intake.(request)
        end)

      assert %{"error" => %{"details" => %{"code" => "not_finished", "execution" => _}}} =
               ended_by_limit(ctx, token, "/executions/")
    end

    test "names its execution when the call is ended while Macus is held up", ctx do
      ExOSIntake.set(ctx.intake, answer: {:late, 1_000_000})
      token = agent!(ctx, "look", false)
      intake = ExOSIntake.handler(ctx.intake)
      test = self()

      # The first question is lost. The next one waits for the store, which
      # knows no deadline, until the call is ended from outside.
      ctx =
        with_router(ctx, fn
          %{path: "/executions/" <> _} ->
            hold_store!(ctx, test)
            :close

          request ->
            intake.(request)
        end)

      assert %{"error" => %{"dispatched" => true, "details" => details}} =
               ended_by_limit(ctx, token, "/executions/")

      release_store!()
      assert %{"code" => "not_finished", "execution" => %{"execution_id" => id}} = details
      assert Enum.any?(requests(ctx), &(&1.path == "/executions/" <> id))
    end

    test "that exOS has not accepted when the call ends claims no execution", ctx do
      intake = ExOSIntake.handler(ctx.intake)

      ctx =
        with_router(ctx, fn
          %{path: "/executions"} -> Process.sleep(:infinity)
          request -> intake.(request)
        end)

      assert %{"error" => %{"dispatched" => true, "details" => details, "message" => message}} =
               ended_by_limit(ctx, agent!(ctx, "look", false), "/executions")

      assert details == %{"code" => "timeout"}
      assert message =~ "The read may have run. Nothing was changed, and calling again is safe."
    end

    test "survives a failed question about its status, and stops at a refused one", ctx do
      token = agent!(ctx, "look", false)
      ExOSIntake.set(ctx.intake, answer: {:late, 0})
      counter = :counters.new(1, [])
      intake = ExOSIntake.handler(ctx.intake)

      replace_router!(ctx, fn
        %{method: "GET", path: "/executions/" <> _} = request ->
          :counters.add(counter, 1, 1)

          case :counters.get(counter, 1) do
            1 -> :close
            # The receipt of another execution says nothing about this one.
            2 -> {200, [], ~s({"execution_id":"other","stage":"failed"})}
            _ -> intake.(request)
          end

        request ->
          intake.(request)
      end)

      assert %{"error" => %{"details" => %{"code" => "result_not_kept"}}} =
               execute(token, "incus_instance_list", %{})

      assert :counters.get(counter, 1) == 3

      replace_router!(ctx, fn
        %{method: "GET", path: "/executions/" <> _} ->
          :counters.add(counter, 1, 1)
          ExOSIntake.forbidden()

        request ->
          intake.(request)
      end)

      assert %{"error" => %{"details" => %{"code" => "not_finished"}}} =
               execute(token, "incus_instance_list", %{})

      assert :counters.get(counter, 1) == 4
      assert length(ExOSIntake.submissions(ctx.intake)) == 2
    end

    test "says what an answer without an execution proves", ctx do
      token = agent!(ctx, "look", false)

      for {status, code, kind, dispatched} <- [
            {400, "project_required", "invalid_input", false},
            {409, "dispatch_conflict", "not_ready", false},
            {401, "assertion_expired", "not_ready", false},
            # exOS checks access again after it ran, and a 503 may follow it too.
            {403, "execution_not_readable", "dispatch_failed", true},
            {503, "journal_unavailable", "dispatch_failed", true},
            {503, "exos_unavailable", "dispatch_failed", true}
          ] do
        intake = ExOSIntake.handler(ctx.intake)

        router =
          replace_router!(ctx, fn
            %{path: "/executions"} -> ExOSIntake.refuse(status, code, "from exOS")
            request -> intake.(request)
          end)

        assert %{"error" => error} = execute(token, "incus_instance_list", %{})

        assert %{"kind" => ^kind, "dispatched" => ^dispatched, "details" => %{"code" => ^code}} =
                 error

        if dispatched,
          do: assert(error["message"] =~ "Nothing was changed, and calling again is safe."),
          else: assert(error["message"] == "from exOS")

        assert Enum.count(ExOSRouter.requests(router), &(&1.path == "/executions")) == 1
      end
    end

    test "is exos_unavailable without exOS, and nothing goes around it", ctx do
      token = agent!(ctx, "look", false)

      for handler <- [
            fn _ -> ExOSIntake.refuse(503, "exos_unavailable", "core is away") end,
            fn _ -> :close end,
            fn _ -> {200, [], "{}"} end,
            :stopped,
            :not_configured
          ] do
        :ok = with {:error, :not_found} <- stop_supervised(ExOSRouter), do: :ok
        if is_function(handler), do: router!(ctx, handler)
        if handler == :not_configured, do: put_env(Macus.MCP.ExOS, [])

        assert %{"error" => %{"kind" => "not_ready", "dispatched" => false, "details" => details}} =
                 execute(token, "incus_instance_list", %{})

        assert details["code"] == "exos_unavailable"
      end

      # Host operations stay local. The runtime itself is not there in a test.
      both = both!(ctx)

      arguments = %{
        "cassette" => "macus",
        "operation_id" => "macus_runtime_status",
        "input" => %{}
      }

      assert %{"source" => "macus", "operation_error" => _} = tool("execute", arguments, both)
      assert %{"results" => [_ | _], "unavailable" => [_]} = search(both, %{"query" => "status"})
      refute_received :incus_reached
    end

    test "ends with its token", ctx do
      token = agent!(ctx, "look", false)
      assert %{"result" => _} = execute(token, "incus_instance_list", %{})
      run(ctx, fn -> {:ok, [_]} = Agents.remove(ctx.uid, "look") end)
      Macus.Auth.Bearer.invalidate()
      assert rpc("tools/list", %{}, token).status == 401
      assert length(ExOSIntake.submissions(ctx.intake)) == 1
    end
  end

  describe "a create through exOS" do
    setup ctx do
      exos(ctx)
      input = %{"project" => "agents", "name" => "web", "image" => %{"alias" => "debian/13"}}
      keyed = Map.put(input, "idempotency_key", "build-1")
      %{token: agent!(ctx, "change", true), input: input, keyed: keyed}
    end

    test "is offered with the key that it needs, only to an agent that may change", ctx do
      assert [%{"operation_id" => @create, "input_schema" => schema, "destructive" => true}] =
               search(ctx.token, %{"query" => "create", "source" => "opsmaru_incus"})["results"]

      assert %{"idempotency_key" => %{"type" => "string"}, "image" => _} = schema["properties"]
      assert schema["required"] == ["name", "image", "idempotency_key"]

      assert schema["properties"]["idempotency_key"]["description"] =~
               "at most 256 bytes in UTF-8"

      look = agent!(ctx, "look", false)
      assert ids(search(look, %{"query" => "create", "source" => "opsmaru_incus"})) == []
    end

    test "waits for the owner, and the same call shows its state until it ended", ctx do
      first = execute(ctx.token, @create, Map.put(ctx.keyed, "target_id", "vz-1"))
      assert %{"result" => result, "operation_id" => @create, "source" => "opsmaru_incus"} = first
      assert %{"governance" => governance, "message" => message} = result

      assert %{"execution_id" => id, "stage" => "awaiting_approval", "target_id" => "vz-1"} =
               governance

      assert message =~ "Nothing has been created yet. The owner has to approve this first"
      assert Map.keys(result) == ["governance", "message"]

      assert stage(execute(ctx.token, @create, ctx.keyed)) == {id, "awaiting_approval"}
      assert ExOSIntake.created(ctx.intake) == []
      ExOSIntake.decide(ctx.intake, :approve)
      assert %{"result" => %{"message" => done}} = last = execute(ctx.token, @create, ctx.keyed)
      assert stage(last) == {id, "succeeded"}
      assert done == "The instance was created. Read it with incus_instance_get."
      assert ExOSIntake.created(ctx.intake) == [ctx.input]

      # The same bytes each time, each time signed afresh for the owner's time.
      submissions = for %{path: "/executions"} = request <- requests(ctx), do: request
      assert [%{body: body}] = Enum.uniq_by(submissions, & &1.body)
      assert %{"steps" => [%{"input" => sent}]} = Jason.decode!(body)
      assert sent == ctx.input
      assert submissions |> Enum.uniq_by(& &1.claims["id"]) |> length() == 3

      for %{claims: claims} <- submissions do
        assert claims["principal"] == "agent:change"

        assert Enum.sort(claims["scopes"]) ==
                 Enum.sort(["executions.mutate", "incus.write" | @submit])

        assert_in_delta claims["deadline"], System.os_time(:millisecond) + 300_000, 60_000
      end

      refute_received :incus_reached
    end

    test "is found again after its answer was lost and the server restarted", ctx do
      ExOSIntake.set(ctx.intake, answer: :lost)
      assert %{"error" => error} = execute(ctx.token, @create, ctx.keyed)
      assert %{"kind" => "dispatch_failed", "dispatched" => true} = error
      assert error["message"] =~ "It is not known whether exOS has this request. Repeat this call"
      assert length(ExOSIntake.submissions(ctx.intake)) == 1

      ExOSIntake.set(ctx.intake, answer: :whole)
      dir = Configuration.gateway_dir(ctx.state)

      for child <- [Macus.Store.RouteGate, Macus.Store.Expiry, Macus.Repo],
          do: :ok = stop_supervised({child, dir})

      StoreFixtures.start!(ctx.state, ctx.uid)

      assert {_id, "awaiting_approval"} = stage(execute(ctx.token, @create, ctx.keyed))
      ExOSIntake.decide(ctx.intake, :approve)
      assert {_id, "succeeded"} = stage(execute(ctx.token, @create, ctx.keyed))
      assert length(ExOSIntake.submissions(ctx.intake)) == 1
      assert ExOSIntake.created(ctx.intake) == [ctx.input]
    end

    test "is one request when the same call arrives several times at once", ctx do
      stages =
        1..6
        |> Task.async_stream(fn _ -> stage(execute(ctx.token, @create, ctx.keyed)) end,
          max_concurrency: 6,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, stage} -> stage end)

      assert [{_id, "awaiting_approval"}] = Enum.uniq(stages)
      assert length(ExOSIntake.submissions(ctx.intake)) == 1
    end

    test "is refused when a key is used for a changed call, and needs a key", ctx do
      {id, _} = stage(execute(ctx.token, @create, ctx.keyed))
      sent = length(requests(ctx))

      for changed <- [
            Map.put(ctx.keyed, "name", "db"),
            Map.put(ctx.keyed, "start", true),
            Map.put(ctx.keyed, "project", "builds")
          ] do
        assert %{"error" => error} = execute(ctx.token, @create, changed)
        assert %{"kind" => "invalid_input", "dispatched" => false} = error
        assert error["details"] == %{"code" => "idempotency_key_used"}
      end

      for key <- [nil, "", 1, String.duplicate("k", 257)] do
        input = if key, do: Map.put(ctx.input, "idempotency_key", key), else: ctx.input
        assert %{"error" => error} = execute(ctx.token, @create, input)
        assert %{"kind" => "invalid_input", "dispatched" => false, "message" => message} = error
        assert message =~ "needs an idempotency_key"
      end

      assert length(requests(ctx)) == sent

      # Another agent's key of the same name is its own.
      other = agent!(ctx, "other", true)
      {other_id, "awaiting_approval"} = stage(execute(other, @create, ctx.keyed))
      assert other_id != id
    end

    test "takes a key of up to 256 bytes, however few characters they are", ctx do
      longest = String.duplicate("é", 128)
      assert byte_size(longest) == 256
      input = Map.put(ctx.input, "idempotency_key", longest)
      assert {_id, "awaiting_approval"} = stage(execute(ctx.token, @create, input))
      sent = length(requests(ctx))

      for key <- [longest <> "k", String.duplicate("鍵", 86)] do
        assert String.length(key) < 256
        input = Map.put(ctx.input, "idempotency_key", key)
        assert %{"error" => error} = execute(ctx.token, @create, input)
        assert %{"kind" => "invalid_input", "dispatched" => false, "message" => message} = error
        assert message =~ "needs an idempotency_key of 1 to 256 bytes"
      end

      assert length(requests(ctx)) == sent
    end

    test "keeps its request when exOS changes or withdraws the contract", ctx do
      {id, _} = stage(execute(ctx.token, @create, ctx.keyed))
      ExOSIntake.withdraw(ctx.intake, @create)
      assert {^id, "awaiting_approval"} = stage(execute(ctx.token, @create, ctx.keyed))

      again = Map.put(ctx.keyed, "idempotency_key", "build-2")
      assert %{"error" => %{"kind" => "not_found"}} = execute(ctx.token, @create, again)
    end

    test "names the operation that asks for a project when it has none", ctx do
      input = Map.delete(ctx.keyed, "project")

      for without <- [input, Map.put(input, "project", nil), Map.put(input, "project", "")] do
        assert %{"error" => error} = execute(ctx.token, @create, without)
        assert %{"kind" => "invalid_input", "dispatched" => false} = error
        assert error["details"] == %{"code" => "project_required"}
        assert error["message"] =~ "needs a project, so this call was not sent. Run #{@request} "
        assert byte_size(error["message"]) <= 256
      end

      # Nothing was asked, and the key is still free.
      assert requests(ctx) == []
      assert {_id, "awaiting_approval"} = stage(execute(ctx.token, @create, ctx.keyed))
    end

    test "for a project that Macus still opens is not sent, and only its agent learns why",
         ctx do
      project(ctx.token, repository("upmaru/macus"))
      [request] = run(ctx, &Requests.waiting/0)
      {:ok, made} = run(ctx, fn -> Requests.approve(ctx.uid, request.id, 1, "macus") end)
      input = Map.put(ctx.keyed, "project", "macus")

      refused = fn ->
        assert %{"error" => error} = execute(ctx.token, @create, input)
        assert %{"kind" => "not_ready", "dispatched" => false} = error
        assert error["details"] == %{"code" => "project_not_ready"}
        assert error["message"] =~ "Macus does not have this project ready"
        assert byte_size(error["message"]) <= 256
      end

      # At every step, also when exOS would allow it already.
      refused.()

      for step <- [&Projects.made/1, &Projects.covered/1] do
        {:ok, _} = run(ctx, fn -> step.(made.id) end)
        refused.()
      end

      confirmed!(ctx)
      refused.()
      assert requests(ctx) == []

      # Another agent gets what exOS says about a project that it does not have.
      other = agent!(ctx, "other", true)
      sent = length(requests(ctx))
      assert %{"error" => %{"details" => details}} = execute(other, @create, input)
      assert details == %{"code" => "execution_forbidden"}
      assert length(requests(ctx)) > sent
      ExOSIntake.set(ctx.intake, projects: ["agents", "macus"])
      assert {_id, "awaiting_approval"} = stage(execute(other, @create, input))

      # A create in another project does not wait for it.
      assert {_id, "awaiting_approval"} =
               stage(execute(ctx.token, @create, %{ctx.keyed | "idempotency_key" => "else"}))

      # The key is still free.
      {:ok, _} = run(ctx, fn -> Projects.opened(made.id) end)
      assert {id, "awaiting_approval"} = stage(execute(ctx.token, @create, input))

      # Closed and opened again, the same call is not sent again either.
      {:ok, _} = run(ctx, fn -> Projects.close(ctx.uid, {made.id, 1}) end)

      {:ok, :ok} =
        run(ctx, fn ->
          Macus.Repo.transaction(fn ->
            for grant <- Grants.open(), do: Grants.narrow!(grant, Grants.scope())
            Grants.confirm_ended!(500)
          end)
        end)

      address = %Macus.Access.Source{kind: :repository, address: "github.com/upmaru/macus"}

      {:ok, _} =
        run(ctx, fn -> Projects.open(ctx.uid, address, "macus", "agent:change") end)

      count = length(requests(ctx))
      assert %{"error" => error} = execute(ctx.token, @create, input)
      assert %{"kind" => "not_ready", "dispatched" => false} = error
      assert error["details"]["reason"] == "project_not_ready"
      assert error["message"] =~ "Another call with this idempotency_key may have been"
      assert length(requests(ctx)) == count
      assert is_binary(id)
    end

    test "claims neither an instance nor its absence at any other stage", ctx do
      for {stage, text} <- [
            {"recorded", "Nothing has been created yet."},
            {"awaiting_approval", "The owner has to approve this first"},
            {"running", "The instance may have been created"},
            # exOS has given these names up, and gives a write no `denied`.
            {"pending", "The instance may have been created"},
            {"accepted", "The instance may have been created"},
            {"completed", "The instance may have been created"},
            {"denied", "The instance may have been created"},
            {"new_in_exos", "The instance may have been created"}
          ] do
        ExOSIntake.set(ctx.intake, waiting: stage)
        # The first ones are asked about until the call ends.
        put_env(CallLimit, call_ms: 3_000)
        input = Map.put(ctx.keyed, "idempotency_key", stage)
        answer = execute(ctx.token, @create, input)
        assert {_id, ^stage} = stage(answer)
        assert answer["result"]["message"] =~ text
      end
    end

    test "that exOS does not allow created nothing, and its key stays bound", ctx do
      input = Map.put(ctx.keyed, "project", "default")
      assert %{"error" => error} = execute(ctx.token, @create, input)
      assert %{"kind" => "not_found", "dispatched" => false} = error
      assert error["details"] == %{"code" => "execution_forbidden"}

      assert error["message"] ==
               "exOS does not allow this, and does not say why. Nothing was created. A changed call needs a new idempotency_key."

      assert ExOSIntake.submissions(ctx.intake) == []
      new = Map.put(ctx.keyed, "idempotency_key", "build-2")
      assert {_id, "awaiting_approval"} = stage(execute(ctx.token, @create, new))
    end

    test "that exOS stops allowing is open until no earlier call can reach it", ctx do
      # The first call is lost on its way, so exOS has nothing.
      intake = ExOSIntake.handler(ctx.intake)

      with_router(ctx, fn
        %{path: "/executions"} -> :close
        request -> intake.(request)
      end)

      assert %{"error" => %{"dispatched" => true}} = execute(ctx.token, @create, ctx.keyed)
      ctx = with_router(ctx, intake)
      ExOSIntake.set(ctx.intake, projects: ["lab"])

      for _ <- 1..2 do
        assert %{"error" => error} = execute(ctx.token, @create, ctx.keyed)
        assert %{"kind" => "dispatch_failed", "dispatched" => true} = error
        assert error["details"] == %{"code" => "execution_forbidden"}
        assert error["message"] =~ "It is not known yet whether an instance is created."
        refute error["message"] =~ "Nothing was created"
      end

      # exOS may take each for five minutes, and a minute more for the clocks.
      run(ctx, fn ->
        assert [_, _, _] = deliveries = Macus.Repo.all(Macus.Store.WorkloadDelivery)

        for %{accepted_until: until, inserted_at: sent} <- deliveries,
            do: assert(DateTime.diff(until, sent) in 360..420)
      end)

      later!(ctx)
      assert %{"error" => error} = execute(ctx.token, @create, ctx.keyed)
      assert %{"kind" => "not_found", "dispatched" => false, "message" => message} = error
      assert message =~ "Nothing was created."

      # Nothing was tried again meanwhile.
      assert ExOSIntake.submissions(ctx.intake) == []
      paths = for %{path: "/executions"} <- requests(ctx), do: 1
      assert length(paths) == 3
    end

    for lost <- [:table, :store] do
      test "that exOS does not allow stays open without the #{lost} that could tell", ctx do
        intake = ExOSIntake.handler(ctx.intake)
        test = self()

        with_router(ctx, fn
          %{path: "/executions"} ->
            send(test, {:asked, self()})
            assert_receive :answer, 10_000
            ExOSIntake.forbidden()

          request ->
            intake.(request)
        end)

        call = Task.async(fn -> execute(ctx.token, @create, ctx.keyed) end)
        assert_receive {:asked, router}, 10_000

        case unquote(lost) do
          :table -> run(ctx, fn -> Macus.Repo.query!("DROP TABLE workload_deliveries") end)
          :store -> :ok = stop_supervised({Macus.Repo, Configuration.gateway_dir(ctx.state)})
        end

        send(router, :answer)
        assert %{"error" => error} = Task.await(call, 20_000)
        assert %{"kind" => "dispatch_failed", "dispatched" => true} = error
        refute error["message"] =~ "Nothing was created"
      end
    end

    test "that this caller may no longer read is not claimed either way", ctx do
      {_id, _} = stage(execute(ctx.token, @create, ctx.keyed))
      ExOSIntake.decide(ctx.intake, :approve)
      ExOSIntake.set(ctx.intake, readable: false)
      later!(ctx)

      assert %{"error" => error} = execute(ctx.token, @create, ctx.keyed)
      assert %{"kind" => "dispatch_failed", "dispatched" => true} = error
      assert error["details"] == %{"code" => "execution_not_readable"}
      assert error["message"] =~ "exOS has this request"
      assert error["message"] =~ "It is not known whether the instance was created."
      assert length(ExOSIntake.submissions(ctx.intake)) == 1
    end

    test "that was not submitted says why, and that nothing was created", ctx do
      texts =
        for reason <- Executions.reasons() do
          input = Map.put(ctx.keyed, "idempotency_key", reason)
          {id, _} = stage(execute(ctx.token, @create, input))
          ExOSIntake.decide(ctx.intake, {:withhold, reason})

          assert %{"operation_error" => %{"error" => error}, "dispatched" => true} =
                   execute(ctx.token, @create, input)

          assert error["kind"] == "not_submitted"

          assert error["governance"] == %{
                   "execution_id" => id,
                   "stage" => "not_submitted",
                   "reason" => reason,
                   "target_id" => "vz-1"
                 }

          assert [_, _] =
                   String.split(
                     error["message"],
                     " Nothing was created. Another try needs a new idempotency_key."
                   )

          error["message"]
        end

      assert length(texts) == 9
      assert texts == Enum.uniq(texts)

      # A reason that Macus does not know changes nothing about the instance.
      {_id, _} = stage(execute(ctx.token, @create, ctx.keyed))
      ExOSIntake.decide(ctx.intake, {:withhold, "new_in_exos"})
      assert %{"operation_error" => %{"error" => error}} = execute(ctx.token, @create, ctx.keyed)
      assert error["message"] =~ "exOS did not start this. Nothing was created."
      refute Map.has_key?(error["governance"], "reason")
      assert ExOSIntake.created(ctx.intake) == []
    end

    test "that the owner refuses, fails or loses says what is known", ctx do
      for {decision, kind, text} <- [
            {:deny, "not_submitted", "The owner refused this"},
            {:fail, "native", "whether it left an instance"},
            {:lose, "indeterminate", "It is not known whether the instance was created."}
          ] do
        input = Map.put(ctx.keyed, "idempotency_key", "#{decision}")
        {id, _} = stage(execute(ctx.token, @create, input))
        ExOSIntake.decide(ctx.intake, decision)

        assert %{"operation_error" => %{"error" => error}, "dispatched" => true} =
                 execute(ctx.token, @create, input)

        assert %{"kind" => ^kind, "governance" => %{"execution_id" => ^id}} = error
        assert error["message"] =~ text
        assert error["message"] =~ "Nothing was created." == (decision == :deny)
      end

      assert ExOSIntake.created(ctx.intake) == []
    end

    test "that is approved within the call is reported at its end", ctx do
      ExOSIntake.set(ctx.intake, waiting: "recorded")
      intake = ExOSIntake.handler(ctx.intake)

      ctx =
        with_router(ctx, fn
          %{path: "/executions/" <> _} = request ->
            ExOSIntake.decide(ctx.intake, :approve)
            intake.(request)

          request ->
            intake.(request)
        end)

      assert {_id, "succeeded"} = stage(execute(ctx.token, @create, ctx.keyed))
      assert ExOSIntake.created(ctx.intake) == [ctx.input]
    end

    test "that still waits when the call ends names its execution", ctx do
      ExOSIntake.set(ctx.intake, waiting: "recorded")
      answer = ended_by_limit(ctx, ctx.token, "/executions/", {@create, ctx.keyed})
      assert {_id, "recorded"} = stage(answer)
      assert answer["result"]["message"] =~ "Nothing has been created yet."
      assert length(ExOSIntake.submissions(ctx.intake)) == 1
    end

    test "that exOS has not accepted when the call ends is not claimed to be unsent", ctx do
      intake = ExOSIntake.handler(ctx.intake)

      ctx =
        with_router(ctx, fn
          %{path: "/executions"} -> Process.sleep(:infinity)
          request -> intake.(request)
        end)

      assert %{"error" => %{"dispatched" => true, "details" => details, "message" => message}} =
               ended_by_limit(ctx, ctx.token, "/executions", {@create, ctx.keyed})

      assert details == %{"code" => "timeout"}
      assert message =~ "It is not known whether exOS has this request."
    end

    test "that is refused on a repeated call may still exist", ctx do
      {id, _} = stage(execute(ctx.token, @create, ctx.keyed))
      intake = ExOSIntake.handler(ctx.intake)

      for {path, handler} <- [
            {"/executions",
             fn _ -> ExOSIntake.refuse(400, "unsupported_execution_api", "no") end},
            {"/executions", fn _ -> ExOSIntake.refuse(429, "limit_exceeded", "later") end},
            {"/executions", fn _ -> ExOSIntake.refuse(503, "exos_unavailable", "away") end},
            {"/executions", fn _ -> :close end}
          ] do
        with_router(ctx, fn
          %{path: ^path} = request -> handler.(request)
          request -> intake.(request)
        end)

        assert %{"error" => %{"dispatched" => true, "message" => message}} =
                 execute(ctx.token, @create, ctx.keyed)

        assert message =~ "It is not known whether exOS has this request."
      end

      :ok = stop_supervised(ExOSRouter)
      assert %{"error" => %{"dispatched" => true}} = execute(ctx.token, @create, ctx.keyed)

      router!(ctx, intake)
      assert {^id, "awaiting_approval"} = stage(execute(ctx.token, @create, ctx.keyed))

      # A first call that exOS did not get was not sent.
      :ok = stop_supervised(ExOSRouter)
      new = Map.put(ctx.keyed, "idempotency_key", "build-2")

      assert %{"error" => %{"kind" => "not_ready", "dispatched" => false} = error} =
               execute(ctx.token, @create, new)

      assert error["message"] =~ @unsent
    end

    test "that Macus cannot look up is not claimed never to have been sent", ctx do
      {id, _} = stage(execute(ctx.token, @create, ctx.keyed))
      sent = length(requests(ctx))
      client = Application.get_env(:macus, Macus.MCP.ExOS)
      put_env(Macus.MCP.ExOS, client: nil)

      assert %{"error" => error} = execute(ctx.token, @create, ctx.keyed)
      assert %{"kind" => "not_ready", "dispatched" => false, "message" => message} = error
      assert message =~ @unsent
      assert length(requests(ctx)) == sent

      Application.put_env(:macus, Macus.MCP.ExOS, client)
      assert {^id, "awaiting_approval"} = stage(execute(ctx.token, @create, ctx.keyed))
    end

    test "is not found for an agent that may not change, and nothing is sent", ctx do
      {_id, _} = stage(execute(ctx.token, @create, ctx.keyed))
      sent = length(requests(ctx))

      # The same agent after the owner took the changes back, and a token that
      # only holds the scopes.
      for token <- [
            agent!(ctx, "look", false),
            agent!(ctx, "change", false),
            token!(ctx, "ci", ["incus.read", "incus.write"])
          ],
          input <- [ctx.keyed, ctx.input] do
        assert %{"error" => %{"kind" => "not_found", "dispatched" => false}} =
                 execute(token, @create, input)
      end

      assert length(requests(ctx)) == sent
      refute_received :incus_reached
    end

    test "is not sent for another target", ctx do
      assert %{"error" => %{"kind" => "invalid_input", "dispatched" => false}} =
               execute(ctx.token, @create, Map.put(ctx.keyed, "target_id", "vz-2"))

      assert ExOSRouter.requests(ctx.router) == []
    end

    test "that exOS refuses at first does not deny another call with its key", ctx do
      intake = ExOSIntake.handler(ctx.intake)

      with_router(ctx, fn
        %{path: "/executions"} -> ExOSIntake.refuse(429, "limit_exceeded", "too many requests")
        request -> intake.(request)
      end)

      assert %{"error" => %{"kind" => "not_ready", "dispatched" => false} = error} =
               execute(ctx.token, @create, ctx.keyed)

      assert error["message"] =~ "exOS did not accept this call: too many requests. " <> @unsent
      assert error["details"]["code"] == "limit_exceeded"
    end

    test "is not sent when Macus cannot remember it", ctx do
      for table <- ["workload_deliveries", "workload_dispatches"] do
        run(ctx, fn ->
          Macus.Repo.query!("""
          CREATE TRIGGER full_#{table} BEFORE INSERT ON #{table}
          BEGIN SELECT RAISE(ABORT, 'full'); END
          """)
        end)

        input = Map.put(ctx.keyed, "idempotency_key", table)
        assert %{"error" => error} = execute(ctx.token, @create, input)
        assert %{"kind" => "not_ready", "dispatched" => false} = error

        # Another call can have stored and sent it since the key was looked up.
        assert error["message"] =~ @unsent
        assert error["details"]["reason"] == "store_unavailable"
      end

      refute Enum.any?(requests(ctx), &(&1.path == "/executions"))
    end

    test "is not known when the secret of its digest is gone or another one", ctx do
      {id, _} = stage(execute(ctx.token, @create, ctx.keyed))
      sent = length(requests(ctx))
      path = DispatchSecret.path(ctx.state)
      secret = File.read!(path)

      for change <- [
            fn -> File.rm!(path) end,
            fn -> File.write!(path, :crypto.strong_rand_bytes(32)) end
          ],
          input <- [ctx.keyed, Map.put(ctx.keyed, "name", "db")] do
        change.()
        assert %{"error" => error} = execute(ctx.token, @create, input)
        assert %{"kind" => "dispatch_failed", "dispatched" => true} = error
        assert error["details"] == %{"code" => "dispatch_secret_changed"}
        assert error["message"] =~ "It is not known whether the instance was created."
      end

      assert length(requests(ctx)) == sent

      # A new key works with the new secret, and the old one with its own.
      new = Map.put(ctx.keyed, "idempotency_key", "build-2")
      assert {_id, "awaiting_approval"} = stage(execute(ctx.token, @create, new))
      File.write!(path, secret)
      assert {^id, "awaiting_approval"} = stage(execute(ctx.token, @create, ctx.keyed))
    end

    test "is not sent while others can reach the secret, or it is damaged", ctx do
      {id, _} = stage(execute(ctx.token, @create, ctx.keyed))
      sent = length(requests(ctx))
      path = DispatchSecret.path(ctx.state)
      secret = File.read!(path)

      for {break, repair, reason} <- [
            {fn -> File.chmod!(path, 0o644) end, fn -> File.chmod!(path, 0o600) end, "unsafe"},
            {fn -> File.write!(path, "short") end, fn -> File.write!(path, secret) end, "invalid"}
          ] do
        break.()

        for key <- ["build-1", "build-2"] do
          input = Map.put(ctx.keyed, "idempotency_key", key)

          assert %{"error" => %{"dispatched" => false} = error} =
                   execute(ctx.token, @create, input)

          assert error["message"] =~ @unsent
          assert error["details"]["reason"] == "dispatch_secret_" <> reason
        end

        repair.()
      end

      assert length(requests(ctx)) == sent
      assert {^id, "awaiting_approval"} = stage(execute(ctx.token, @create, ctx.keyed))
    end

    test "leaves neither its input nor its key in the store", ctx do
      secret = "hunter2-hunter2"

      input =
        Map.merge(ctx.input, %{
          "idempotency_key" => "key-" <> secret,
          "config" => %{"environment.DB_PASSWORD" => secret}
        })

      assert {_id, "awaiting_approval"} = stage(execute(ctx.token, @create, input))

      run(ctx, fn ->
        assert %{rows: [row]} = Macus.Repo.query!("SELECT * FROM workload_dispatches")
        assert "agent:change" in row

        # The body cannot be tried out with what the row holds.
        body = Enum.find_value(requests(ctx), &(&1.path == "/executions" && &1.body))
        plain = :crypto.hash(:sha256, body)
        refute Base.encode16(plain, case: :lower) in row
        refute File.read!(DispatchSecret.path(ctx.state)) in row
        {:ok, key} = DispatchSecret.fetch(ctx.state, ctx.uid)
        assert DispatchSecret.digest(key, body) in row
      end)

      for file <- Path.wildcard(Path.join(Configuration.gateway_dir(ctx.state), "macus.db*")),
          do: refute(File.read!(file) =~ secret)
    end
  end

  describe "a request for a project" do
    setup ctx do
      exos(ctx)
      %{token: agent!(ctx, "claude", true)}
    end

    test "is found only by an agent that may ask for changes", ctx do
      found = search(ctx.token, %{"query" => "project repository", "limit" => 1})
      assert [%{"cassette" => "macus", "source" => "macus"} = operation] = found["results"]
      assert %{"operation_id" => @request, "destructive" => false} = operation
      assert operation["scopes"] == ["incus.write"]
      assert %{"repository" => _, "folder" => _} = operation["input_schema"]["properties"]
      description = operation["description"]
      assert String.length(description) <= 1024
      assert description =~ "only the address or the name"
      assert description =~ "Never send a link, a password or a token"
      assert description =~ "At most 3 of your requests"

      schema = Macus.MCP.DexTool.definition(:exos_search_tool).output_schema
      {:ok, schema} = JSONSchex.compile(schema, draft: "draft2020_12")
      assert :ok = JSONSchex.validate(schema, found)
      {:ok, input} = JSONSchex.compile(operation["input_schema"], draft: "draft2020_12")
      assert :ok = JSONSchex.validate(input, repository("upmaru/macus"))
      assert {:error, _} = JSONSchex.validate(input, %{"repository" => "a/b", "folder" => "a"})

      for query <- [@request, "Folder", "ask owner", "PROJ"] do
        assert @request in ids(search(ctx.token, %{"query" => query, "source" => "macus"}))
      end

      # It takes one of the places that the caller gives to a source.
      listed = search(ctx.token, %{"limit" => 2})
      assert [@request, _host] = ids(listed)
      assert listed["truncated"]
      bare = search(ctx.token, %{"query" => @request, "include_schemas" => false})
      refute Enum.any?(bare["results"], &is_map_key(&1, "input_schema"))

      for arguments <- [
            %{"query" => "project snapshot"},
            %{"query" => @request, "cassette" => "opsmaru_incus"},
            %{"query" => @request, "source" => "opsmaru_incus"},
            %{"query" => @request, "tags" => ["runtime"]}
          ],
          do: refute(@request in ids(search(ctx.token, arguments)))

      look = agent!(ctx, "look", false)

      for token <- [look, token!(ctx, "ci", ["incus.read", "incus.write"])],
          do: refute(@request in ids(search(token, %{"query" => "project"})))

      # exOS has no part in it.
      put_env(Macus.MCP.ExOS, [])
      assert %{"unavailable" => _} = found = search(ctx.token, %{"query" => "project"})
      assert @request in ids(found)
      assert project(ctx.token, repository("upmaru/macus"))["state"] == "waiting"
    end

    test "waits until the agent can use the project, and then names it", ctx do
      waiting = project(ctx.token, repository("upmaru/macus"))
      assert %{"state" => "waiting", "message" => message} = waiting
      assert message =~ "The owner has to agree first"
      assert map_size(waiting) == 2

      for same <- ["github.com/Upmaru/Macus.git", "UPMARU/macus"],
          do: assert(project(ctx.token, repository(same)) == waiting)

      assert [request] = run(ctx, &Requests.waiting/0)
      assert %{principal: "agent:claude", address: "github.com/upmaru/macus"} = request
      {:ok, made} = run(ctx, fn -> Requests.approve(ctx.uid, request.id, 1, "macus") end)

      # Macus makes it, and exOS then has to confirm the access.
      assert project(ctx.token, repository("upmaru/macus")) == waiting
      {:ok, _} = run(ctx, fn -> StoreFixtures.opened(made.id) end)
      assert project(ctx.token, repository("upmaru/macus")) == waiting
      confirmed!(ctx)

      assert %{"state" => "active", "project" => "macus"} =
               project(ctx.token, repository("upmaru/macus"))

      # Also after its token was replaced.
      token = agent!(ctx, "claude", true)
      assert project(token, repository("upmaru/macus"))["project"] == "macus"
      assert run(ctx, &Requests.waiting/0) == []

      # A folder is another one.
      assert project(token, %{"folder" => "macus"})["state"] == "waiting"
      assert ExOSRouter.requests(ctx.router) == []
    end

    test "that the owner denied is not made again, whatever else is asked", ctx do
      project(ctx.token, repository("upmaru/macus"))
      [request] = run(ctx, &Requests.waiting/0)
      {:ok, _} = run(ctx, fn -> Requests.deny(ctx.uid, request.id) end)

      for same <- ["upmaru/macus", "github.com/upmaru/macus.git"] do
        assert %{"state" => "denied", "message" => message} =
                 project(ctx.token, repository(same))

        assert message =~ "The owner denied this. For a day Macus does not ask again"
      end

      assert run(ctx, &Requests.waiting/0) == []
      assert project(ctx.token, repository("other/macus"))["state"] == "waiting"
      # It was denied to one agent.
      assert project(agent!(ctx, "codex", true), repository("upmaru/macus"))["state"] == "waiting"
    end

    test "is one, however often and at the same time it is made", ctx do
      answers =
        1..12
        |> Task.async_stream(fn _ -> project(ctx.token, repository("upmaru/macus")) end,
          max_concurrency: 12,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, answer} -> answer end)

      assert [%{"state" => "waiting"}] = Enum.uniq(answers)
      assert [%{revision: 1}] = run(ctx, fn -> Macus.Repo.all(Request) end)
      assert run(ctx, fn -> Macus.Repo.aggregate(Event.of(Request), :count) end) == 1
    end

    test "is refused while three of the agent wait, also at the same time", ctx do
      answers =
        1..8
        |> Task.async_stream(&execute(ctx.token, @request, %{"folder" => "f#{&1}"}),
          max_concurrency: 8,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, answer} -> answer end)

      assert Enum.count(answers, &(&1["result"]["state"] == "waiting")) == 3
      assert [%{"error" => error}] = answers |> Enum.filter(& &1["error"]) |> Enum.uniq()
      assert %{"kind" => "not_ready", "dispatched" => false} = error
      assert error["details"] == %{"code" => "too_many_requests"}
      assert error["message"] =~ "3 of your requests wait for the owner already"
      assert [first, _, _] = run(ctx, &Requests.waiting/0)

      # Those that wait still answer, and another agent has places of its own.
      assert project(ctx.token, %{"folder" => first.address})["state"] == "waiting"
      assert project(agent!(ctx, "codex", true), %{"folder" => "f"})["state"] == "waiting"

      {:ok, _} = run(ctx, fn -> Requests.deny(ctx.uid, first.id) end)
      assert project(ctx.token, %{"folder" => first.address})["state"] == "denied"
      assert project(ctx.token, %{"folder" => "next"})["state"] == "waiting"
      assert %{"error" => ^error} = execute(ctx.token, @request, %{"folder" => "last"})
    end

    test "does not tell that another agent has the project", ctx do
      project(ctx.token, repository("upmaru/macus"))
      [request] = run(ctx, &Requests.waiting/0)
      {:ok, made} = run(ctx, fn -> Requests.approve(ctx.uid, request.id, 1, "macus") end)
      codex = agent!(ctx, "codex", true)
      free = project(codex, repository("someone/free"))

      # While it is made, open, and closed again.
      assert project(codex, repository("upmaru/macus")) == free
      {:ok, _} = run(ctx, fn -> StoreFixtures.opened(made.id) end)
      confirmed!(ctx)
      assert project(ctx.token, repository("upmaru/macus"))["state"] == "active"
      assert project(codex, repository("upmaru/macus")) == free
      {:ok, _} = run(ctx, fn -> Projects.close(ctx.uid, {made.id, 1}) end)
      assert project(codex, repository("upmaru/macus")) == free

      assert [_, %{kind: "open"}] = run(ctx, &Requests.waiting/0)
    end

    test "is not found without changes allowed now, and nothing is kept", ctx do
      every = ~w(runtime.read runtime.write runtime.delete incus.read incus.write incus.exec
                 incus.delete)
      input = repository("upmaru/macus")
      none = "No such operation is available to this caller."
      earlier = ctx.token
      look = agent!(ctx, "look", false)
      ci = token!(ctx, "ci", every)
      # The same agent with less. Its earlier token ends as soon as it has the new one.
      {:ok, less, client} = run(ctx, fn -> Agents.add(ctx.uid, "claude", false) end)
      id = client.bearer_token.token_id
      {:ok, _, _} = run(ctx, fn -> Agents.complete(ctx.uid, "claude", id) end)
      assert %{status: 401} = execute_any(earlier, input)

      for token <- [look, ci, less],
          sent <- [input, %{"repository" => "https://me:pw@h.example/a/b"}] do
        assert %{"error" => error} = execute(token, @request, sent)
        assert error == %{"kind" => "not_found", "dispatched" => false, "message" => none}
      end

      # From before a rollback, and connected on the direct route.
      through = agent!(ctx, "through", true)
      switch!(ctx, "direct")
      direct = agent!(ctx, "direct", true)

      for token <- [through, direct, ci] do
        assert %{"error" => error} = execute(token, @request, input)
        assert error == %{"kind" => "not_found", "dispatched" => false, "message" => none}

        for arguments <- [%{"query" => "project"}, %{"cassette" => "macus", "limit" => 20}],
            do: refute(@request in ids(search(token, arguments)))
      end

      # From before the next switch.
      StoreFixtures.withdrawn!(ctx.state)
      switch!(ctx, "exos")

      for token <- [through, direct, ci] do
        assert %{"error" => %{"kind" => "not_found"}} = execute(token, @request, input)
        refute @request in ids(search(token, %{"query" => "project"}))
      end

      assert run(ctx, fn -> Macus.Repo.all(Request) end) == []
      refute_received :incus_reached
    end

    test "runs alone, and no call or token answers one", ctx do
      input = repository("upmaru/macus")
      step = %{"cassette" => "macus", "operation_id" => @request, "input" => input}
      host = %{"cassette" => "macus", "operation_id" => "macus_runtime_status", "input" => %{}}

      for steps <- [[step], [host, step], [step, step]] do
        assert %{"error" => error} = tool("execute", %{"steps" => steps}, ctx.token)
        assert %{"kind" => "not_batchable", "dispatched" => false} = error
      end

      assert run(ctx, &Requests.waiting/0) == []
      project(ctx.token, input)
      [request] = run(ctx, &Requests.waiting/0)
      every = token!(ctx, "ci", Macus.Auth.Token.scopes())

      for token <- [ctx.token, every] do
        for word <- ~w(approve deny project), limit = 20 do
          found = ids(search(token, %{"query" => word, "source" => "macus", "limit" => limit}))
          assert found -- [@request] == []
        end

        for operation <- ~w(macus_project_approve macus_project_deny macus_project_open),
            do: assert(%{"error" => %{"kind" => "not_found"}} = execute(token, operation, input))

        for more <- [%{"approve" => true}, %{"id" => request.id, "state" => "approved"}],
            do: assert(%{"error" => _} = execute(token, @request, Map.merge(input, more)))
      end

      assert run(ctx, &Requests.waiting/0) == [request]
    end

    test "says what it refuses, and nothing of an input with a password is anywhere", ctx do
      secret = "MARKERpassword"
      link = "https://me:#{secret}@h.example/a/b"

      log =
        logged(fn ->
          for {input, code} <- [
                {repository(link), "link"},
                {repository("me:#{secret}@h.example/a/b"), "link"},
                {repository("a/b?token=#{secret}"), "link"},
                {repository("me:#{secret}/b"), "characters"},
                {repository(secret), "parts"},
                {repository(String.duplicate(secret, 20)), "too_long"},
                {%{"folder" => link}, "link"},
                {%{"folder" => "../#{secret}"}, "characters"},
                {%{"repository" => [secret]}, "one_input"},
                {%{link => 1}, "one_input"},
                {Map.put(repository("a/b"), link, link), "one_input"},
                {%{}, "one_input"}
              ] do
            assert %{"error" => error} = answer = execute(ctx.token, @request, input)
            assert %{"kind" => "invalid_input", "dispatched" => false} = error
            assert error["details"] == %{"code" => code}
            assert error["message"] =~ "Nothing of it was kept."
            assert byte_size(error["message"]) <= 256
            hidden!(answer, secret)
          end

          # As the name of another argument of the tool it does not get this far. The
          # MCP library refuses it, and names it to the caller alone.
          call = Map.put(call(@request, repository("a/b")), link, link)
          params = %{"name" => "execute", "arguments" => call}
          assert %{status: 400} = rpc("tools/call", params, ctx.token, "execute")

          steps = %{"steps" => [call(@request, repository(link))]}
          hidden!(tool("execute", steps, ctx.token), secret)
        end)

      hidden!(log, secret)
      assert run(ctx, fn -> Macus.Repo.all(Request) end) == []

      for file <- Path.wildcard(Path.join(Configuration.gateway_dir(ctx.state), "**")),
          File.regular?(file),
          do: hidden!(File.read!(file), secret)
    end

    test "that the store cannot take is not made, and its address is in no log or event", ctx do
      secret = "MARKERaddress"

      # What an agent may send, and still belongs in the record alone.
      log =
        logged(fn ->
          assert project(ctx.token, %{"folder" => secret})["state"] == "waiting"

          run(ctx, fn ->
            Macus.Repo.query!("""
            CREATE TRIGGER full_requests BEFORE INSERT ON events
            WHEN NEW.record = 'project_requests'
            BEGIN SELECT RAISE(ABORT, 'full'); END
            """)
          end)

          assert %{status: 500} = failed = execute_any(ctx.token, repository("a/" <> secret))
          hidden!(failed, secret)
          assert [_] = run(ctx, &Requests.waiting/0)

          run(ctx, fn ->
            for table <- ~w(events actors),
                do: hidden!(Macus.Repo.query!("SELECT * FROM #{table}").rows, secret)

            Macus.Repo.query!("DROP TRIGGER full_requests")
            # With SQL that has the address as its parameter.
            Macus.Repo.query!("ALTER TABLE project_requests RENAME COLUMN kind TO other")
          end)

          assert %{status: 500} = failed = execute_any(ctx.token, %{"folder" => secret})
          hidden!(failed, secret)
        end)

      hidden!(log, secret)
    end

    for {how, code} <- [limit: "timeout", rollback: "route_changing"] do
      test "whose call ends by a #{how} is not claimed, and the next call finds out", ctx do
        # Held after the request was made, before its transaction ends.
        id = {__MODULE__, make_ref()}
        held = {self(), :counters.new(1, [])}
        event = [:macus, :repo, :query]
        :ok = :telemetry.attach(id, event, &__MODULE__.on_request_query/4, held)
        on_exit(fn -> :telemetry.detach(id) end)
        input = repository("upmaru/macus")

        answer =
          if unquote(how) == :limit do
            put_env(CallLimit, call_ms: 2_000)
            execute(ctx.token, @request, input)
          else
            gate(wait_ms: 0, grace_ms: 3_600_000)
            call = Task.async(fn -> execute(ctx.token, @request, input) end)
            assert_receive :request_held, 60_000
            assert {:ok, %{ended: 1}} = RouteGate.change(ctx.state, ctx.uid, "direct")
            Task.await(call, 60_000)
          end

        assert %{"error" => error} = answer
        assert %{"kind" => "dispatch_failed", "dispatched" => true} = error
        assert error["details"] == %{"code" => unquote(code)}

        assert error["message"] ==
                 "It is not known whether the owner has this request. Repeat this call to see. It never makes a second request."

        if unquote(how) == :limit do
          put_env(CallLimit, call_ms: 30_000)
          assert project(ctx.token, input)["state"] == "waiting"
          assert length(run(ctx, fn -> Macus.Repo.all(Request) end)) == 1
        else
          assert run(ctx, &Requests.waiting/0) == []
        end
      end
    end
  end

  def on_request_query(_, _, %{source: "events", params: params}, {test, once}) do
    if "project_requests" in params and :counters.get(once, 1) == 0 do
      :counters.add(once, 1, 1)
      send(test, :request_held)
      Process.sleep(:infinity)
    end
  end

  def on_request_query(_, _, _, _), do: :ok

  defp repository(address), do: %{"repository" => address}

  defp project(token, input) do
    assert %{"cassette" => "macus", "source" => "macus", "operation_id" => @request} =
             answer = execute(token, @request, input)

    answer["result"]
  end

  # The answer or the error of the transport.
  defp execute_any(token, input) do
    params = %{"name" => "execute", "arguments" => call(@request, input)}
    rpc("tools/call", params, token, "execute")
  end

  # As if exOS had confirmed every access.
  defp confirmed!(ctx) do
    {:ok, _} =
      run(ctx, fn ->
        Macus.Repo.transaction(fn ->
          for access <- Members.granting(), do: Members.confirm!(access)
        end)
      end)
  end

  # At every level, whatever a test run usually logs.
  defp logged(fun) do
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)
    log = ExUnit.CaptureLog.capture_log(fun)
    Logger.configure(level: level)
    log
  end

  defp hidden!(term, secret) do
    text =
      if is_binary(term),
        do: term,
        else: inspect(term, limit: :infinity, printable_limit: :infinity)

    refute String.downcase(text, :ascii) =~ String.downcase(secret)
  end

  # As if every delivery so far had been made ten minutes ago.
  defp later!(ctx) do
    run(ctx, fn ->
      Macus.Repo.query!("DROP TRIGGER workload_deliveries_no_update")
      past = DateTime.add(DateTime.utc_now(), -600)
      Macus.Repo.update_all(Macus.Store.WorkloadDelivery, set: [accepted_until: past])
    end)
  end

  defp confirmed_reader!(ctx) do
    none = %{"state" => "absent", "reader_key_id" => nil, "host_id" => nil}
    :ok = Identity.settle(ctx.state, ctx.uid, none)
    %{next_reader_key: id, host_id: host} = Identity.status(ctx.state, ctx.uid)

    :ok =
      Identity.settle(ctx.state, ctx.uid, %{none | "reader_key_id" => id, "host_id" => host})

    ReaderKey.path(ctx.state, id)
  end

  test "a missing reader does not change direct access", ctx do
    [spec] = Macus.Control.child_specs(%Store{state: ctx.state, uid: ctx.uid, path: ""})
    start_supervised!(spec)
    file = confirmed_reader!(ctx)
    token = agent!(ctx, "claude", true)
    before = listed(ctx, "claude")
    assert before["workload_route"] == "direct"
    assert [before] == Agents.local_access([before], fn -> flunk("read on direct") end)
    File.rename!(file, file <> ".saved")
    assert {:error, {:reader_key, _}} = Identity.readable(ctx.state, ctx.uid)
    assert listed(ctx, "claude") == before
    assert not_ended?(execute(token, "incus_instance_list", %{}))
    assert_received :incus_reached
    assert ExOSRouter.requests(ctx.router) == []
  end

  # Pause after the first route snapshot has committed and released its
  # connection. The change must finish before the generation is checked.
  def on_route_query(_, _, %{source: "agent_clients"}, {_, once}) do
    Process.put({__MODULE__, once}, :listing)
  end

  def on_route_query(_, _, %{query: "commit"}, {test, once}) do
    if Process.delete({__MODULE__, once}) == :listing and :atomics.add_get(once, 1, 1) == 1 do
      send(test, {:route_read, self()})

      receive do
        :switched -> :ok
      after
        5_000 -> :timeout
      end
    end
  end

  def on_route_query(_, _, _, _), do: :ok

  test "a switch during listing cannot produce an exOS row without its access fields", ctx do
    StoreFixtures.projects!(ctx.state, ctx.uid)
    [spec] = Macus.Control.child_specs(%Store{state: ctx.state, uid: ctx.uid, path: ""})
    start_supervised!(spec)
    agent!(ctx, "claude", true)
    route = "/control/agent-clients"

    assert {200, %{"workload_route" => "direct", "clients" => [before]}} =
             owner(ctx, "GET", %{}, route)

    refute Map.has_key?(before, "project_access")
    assert ExOSRouter.requests(ctx.router) == []
    id = make_ref()

    :ok =
      :telemetry.attach(
        id,
        [:macus, :repo, :query],
        &__MODULE__.on_route_query/4,
        {self(), :atomics.new(1, [])}
      )

    on_exit(fn -> :telemetry.detach(id) end)
    listing = Task.async(fn -> owner(ctx, "GET", %{}, route) end)
    assert_receive {:route_read, caller}, 2_000
    {:ok, _} = run(ctx, fn -> WorkloadRoutes.change(ctx.uid, "exos") end)
    send(caller, :switched)
    assert {200, %{"workload_route" => current, "clients" => [client]}} = Task.await(listing)

    assert current == "exos"
    assert client["workload_route"] == "exos"
    assert is_list(client["projects"])
    assert is_list(client["project_access"])
    assert is_boolean(client["withdrawal_outstanding"])
    assert is_boolean(client["exos_answers"])
  end

  # The owner's command as `macus` sends it, over the control socket.
  describe "what the owner is told about access" do
    setup ctx do
      StoreFixtures.projects!(ctx.state, ctx.uid, ["agents", "builds"])
      {:ok, _} = run(ctx, fn -> WorkloadRoutes.change(ctx.uid, "exos") end)
      [spec] = Macus.Control.child_specs(%Store{state: ctx.state, uid: ctx.uid, path: ""})
      start_supervised!(spec)

      # One exOS, whose policy decides what an agent finds and reads.
      policy = start_supervised!({ExOSPolicy, []})
      ExOSIntake.set(ctx.intake, policy: policy)
      {intake, rules} = {ExOSIntake.handler(ctx.intake), ExOSPolicy.handler(policy)}

      handler = fn
        %{path: "/policy" <> _} = request -> rules.(request)
        request -> intake.(request)
      end

      client = Application.get_env(:macus, Macus.MCP.ExOS)[:client]
      options = [state: ctx.state, uid: ctx.uid, client: client, interval_ms: 3_600_000]
      start_supervised!({Macus.ExOS.OwnerGrantsDelivery, options})
      ctx = with_router(ctx, handler)
      vm = vm!(ctx, 50)
      until(fn -> AccessProgram.covered(vm) == ["agents", "builds"] end)
      Map.merge(ctx, %{policy: policy, handler: handler, vm: vm})
    end

    for {damage, reason} <- [absent: :missing, damaged: :invalid] do
      test "retains grants but reports blocked access when the reader file is #{damage}", ctx do
        file = confirmed_reader!(ctx)
        {working_token, _, healthy} = connect!(ctx, "claude", true)
        host_reply = host(working_token)
        assert looks(healthy) == both("working")
        grants = ExOSPolicy.allowed(ctx.policy, "agent:claude")
        assert {@create, "agents"} in grants

        File.rename!(file, file <> ".saved")

        if unquote(damage == :damaged) do
          File.write!(file, "{}")
          File.chmod!(file, 0o600)
        end

        assert {:error, {:reader_key, unquote(reason)}} = Identity.readable(ctx.state, ctx.uid)
        {token, added, completed} = connect!(ctx, "claude", true)
        listed = listed(ctx, "claude")
        assert completed == listed
        assert ExOSPolicy.allowed(ctx.policy, "agent:claude") == grants
        assert AccessProgram.covered(ctx.vm) == ["agents", "builds"]

        assert %{"unavailable" => [%{"reason" => "reader_key_missing"}]} =
                 search(token, %{"query" => "instance"})

        for {op, input} <- [
              {"incus_instance_list", %{"project" => "agents"}},
              {@create, keyed("agents", "web")}
            ] do
          assert %{
                   "error" => %{
                     "dispatched" => false,
                     "details" => %{"reason" => "reader_key_missing"}
                   }
                 } =
                   execute(token, op, input)
        end

        assert not_ended?(host_reply)
        assert host(token) == host_reply
        assert "macus_runtime_status" in ids(search(token, %{"query" => "runtime status"}))
        {:ok, client} = Macus.MCP.ExOS.client()
        receipt = %{method: "GET", path: "/executions/no-such-id", body: ""}

        assert {:ok, %{status: 404, body: body}} =
                 Macus.ExOS.Agent.request(client, ctx.state, listed["token_id"], receipt)

        assert body =~ "execution_not_found"

        # Restoring this exact key recovers the same token, without a new agreement.
        File.rename!(file <> ".saved", file)
        assert :ok = Identity.readable(ctx.state, ctx.uid)
        restored = listed(ctx, "claude")
        refute Map.has_key?(restored, "access_blocked")
        assert restored["token_id"] == listed["token_id"]
        assert restored["project_access"] == healthy["project_access"]
        assert %{"result" => _} = execute(token, "incus_instance_list", %{"project" => "agents"})

        for row <- [added, completed, listed] do
          assert row["exos_answers"]
          assert row["access_blocked"] == "reader_key_missing"
          assert row["projects"] == ["agents", "builds"]
          assert row["allow_changes"] and row["agreement_needed"] == false
          assert row["token_state"] == "active"
          assert row["scopes"] == healthy["scopes"]
          refute Enum.any?(row["project_access"], &("working" in [&1["look"], &1["create"]]))
        end

        refute listed["withdrawal_outstanding"]
        assert looks(listed) == both("blocked")
        assert Enum.all?(listed["project_access"], &(&1["create"] == "blocked"))
      end
    end

    for routes <- [["direct"], ["direct", "exos"]] do
      test "one listing generation when the route changes to #{inspect(routes)} during policy GET",
           ctx do
        {_, _, before} = connect!(ctx, "claude", true)
        assert looks(before) == both("working")
        # The only remaining policy reader is the owner's listing, not
        # reconciliation kicked by the preceding add or complete.
        :ok = stop_supervised(Macus.ExOS.OwnerGrantsDelivery)
        test = self()
        once = :atomics.new(1, [])

        replace_router!(ctx, fn req ->
          reply = ctx.handler.(req)

          if req.method == "GET" and req.path == "/policy" and :atomics.add_get(once, 1, 1) == 1 do
            send(test, {:waiting_for_policy, self()})

            receive do
              :reply -> :ok
            after
              5_000 -> :timeout
            end
          end

          reply
        end)

        task = Task.async(fn -> owner(ctx, "GET", %{}, "/control/agent-clients") end)
        assert_receive {:waiting_for_policy, responder}, 2_000
        # A concurrent writer must commit before the remote reply is released.
        change =
          Task.async(fn ->
            for route <- unquote(routes) do
              {:ok, _} = run(ctx, fn -> WorkloadRoutes.change(ctx.uid, route) end)
            end
          end)

        committed = Task.yield(change, 4_000)
        send(responder, :reply)
        assert {:ok, _} = committed
        assert {200, %{"workload_route" => route, "clients" => [client]}} = Task.await(task)

        assert {200, %{"workload_route" => current, "clients" => [afterwards]}} =
                 owner(ctx, "GET", %{}, "/control/agent-clients")

        assert current == List.last(unquote(routes))
        refute Map.has_key?(client, "route_changed")
        assert {route, client} == {current, afterwards}
      end
    end

    test "an expired token still shows a local failure without regaining access", ctx do
      file = confirmed_reader!(ctx)
      StoreFixtures.agreed!(ctx.state, ctx.uid, "claude")
      past = DateTime.add(DateTime.utc_now(), -7200)

      {:ok, _, _} =
        run(ctx, fn ->
          Agents.add(ctx.uid, "claude", true,
            now: past,
            expires_at: DateTime.add(past, 3600)
          )
        end)

      list = fn ->
        assert {200, %{"workload_route" => "exos", "clients" => [only]}} =
                 owner(ctx, "GET", %{}, "/control/agent-clients")

        only
      end

      expired = list.()
      assert expired["token_state"] == "expired"
      assert expired["project_access"] == []
      assert expired["allow_changes"] == false
      assert expired["agreement_needed"] == false
      assert "incus.write" in expired["scopes"]
      assert expired["exos_answers"]
      refute Map.has_key?(expired, "access_blocked")

      File.rename!(file, file <> ".saved")
      assert list.() == Map.put(expired, "access_blocked", "reader_key_missing")
      File.rename!(file <> ".saved", file)
      assert list.() == expired

      assert Agents.local_access([expired], fn -> {:error, :store_unavailable} end) ==
               [Map.put(expired, "access_blocked", "access_unavailable")]
    end

    test "a different local failure blocks working access without blaming the reader", ctx do
      {_, _, before} = connect!(ctx, "claude", true)
      assert looks(before) == both("working")
      failure = fn -> {:error, :store_unavailable} end
      [client] = Agents.local_access([before], failure)
      assert client["access_blocked"] == "access_unavailable"
      assert client["exos_answers"]
      assert looks(client) == both("blocked")
      assert Enum.all?(client["project_access"], &(&1["create"] == "blocked"))
    end

    for {reader, blocker} <- [
          healthy: nil,
          missing: "reader_key_missing",
          damaged: "reader_key_missing"
        ] do
      test "repeated route changes give a local answer after one retry with a #{reader} reader",
           ctx do
        file = confirmed_reader!(ctx)
        {_, _, before} = connect!(ctx, "claude", true)
        assert looks(before) == both("working")
        if unquote(reader == :missing), do: File.rename!(file, file <> ".saved")
        damage = if unquote(reader == :damaged), do: file
        reads = change_during_reads!(ctx, "exos", damage)

        assert {200, %{"workload_route" => "exos", "clients" => [client]}} =
                 owner(ctx, "GET", %{}, "/control/agent-clients")

        assert :atomics.get(reads, 1) == 2
        assert client["access_blocked"] == unquote(blocker)
        assert client["route_changed"] == true
        assert client["workload_route"] == "exos"
        assert client["exos_answers"] == false
        assert client["agreement_needed"] and client["allow_changes"] == false
        assert client["token_id"] == before["token_id"]
        assert looks(client) in [both("waiting"), both("unknown")]
        assert Enum.all?(client["project_access"], &is_nil(&1["create"]))
      end
    end

    test "a second invalidated policy read ending on direct shows only the current route", ctx do
      {_, _, before} = connect!(ctx, "claude", true)
      reads = change_during_reads!(ctx, "direct")

      assert {200, %{"workload_route" => "direct", "clients" => [client]}} =
               owner(ctx, "GET", %{}, "/control/agent-clients")

      assert :atomics.get(reads, 1) == 2
      assert client == listed(ctx, "claude")
      assert client["token_id"] == before["token_id"]
      assert client["workload_route"] == "none"
      refute client["allow_changes"]

      for key <- ~w(route_changed exos_answers project_access access_blocked) do
        refute Map.has_key?(client, key)
      end
    end

    test "an add still returns its issued token after both policy reads are invalidated", ctx do
      StoreFixtures.had!(ctx.state, ctx.uid, "claude")
      reads = change_during_reads!(ctx, "exos")
      body = %{"name" => "claude", "allow_changes" => false}

      assert {201, %{"token" => token, "client" => client}} =
               owner(ctx, "POST", body, "/control/agent-clients")

      assert :atomics.get(reads, 1) == 2
      assert client["route_changed"] == true
      assert client["exos_answers"] == false
      assert client["workload_route"] == "exos"
      assert looks(client) in [both("waiting"), both("unknown")]
      assert listed(ctx, "claude")["token_id"] == client["token_id"]
      assert "macus_runtime_status" in ids(search(token, %{"query" => "runtime status"}))
    end

    test "is no access where the certificate of exOS does not cover the project", ctx do
      connect!(ctx, "claude", true)
      access = fn -> listed(ctx, "claude")["project_access"] end

      row = fn name, state ->
        %{"project" => name, "look" => state, "create" => state}
      end

      assert access.() == [row.("agents", "working"), row.("builds", "working")]

      for reason <- ["missing", "unrestricted"] do
        AccessProgram.change(ctx.vm, skip: %{"builds" => reason})
        assert access.() == [row.("agents", "working"), row.("builds", "refused")]
      end

      AccessProgram.change(ctx.vm, skip: %{}, answer: :dropped)
      AccessProgram.restart(ctx.vm)
      assert access.() == [row.("agents", "waiting"), row.("builds", "waiting")]

      for {changes, state} <- [
            {[mode: 503], "unknown"},
            {[mode: %{state: "unavailable"}], "unknown"},
            {[mode: %{state: "absent"}], "refused"},
            {[mode: :ready, runtime: "stopped"], "unknown"}
          ] do
        AccessProgram.change(ctx.vm, changes)
        assert access.() == [row.("agents", state), row.("builds", state)]
      end
    end

    test "is refused where exOS's policy refuses it, whatever the certificate covers", ctx do
      [reads | rest] = ExOSPolicy.baseline()["grants"]
      grants = [%{reads | "namespaces" => ["agents"]} | rest]
      baseline = %{ExOSPolicy.baseline() | "grants" => grants}
      ExOSPolicy.set(ctx.policy, baseline: baseline, current: nil)
      connect!(ctx, "claude", false)
      assert looks(listed(ctx, "claude")) == %{"agents" => "working", "builds" => "refused"}
      AccessProgram.change(ctx.vm, mode: 503)
      assert looks(listed(ctx, "claude")) == %{"agents" => "unknown", "builds" => "refused"}
    end

    test "is what each of the three reads finds, in every project", ctx do
      [reads | rest] = ExOSPolicy.baseline()["grants"]
      asks = %{reads | "id" => "asks", "namespaces" => ["builds"], "approval" => "always"}

      for {grants, expected} <- [
            {[reads | rest], %{"agents" => "working", "builds" => "working"}},
            {[%{reads | "namespaces" => ["agents"]} | rest],
             %{"agents" => "working", "builds" => "refused"}},
            {[reads, asks | rest], %{"agents" => "working", "builds" => "refused"}},
            {[%{reads | "approval" => "always"} | rest],
             %{"agents" => "refused", "builds" => "refused"}}
          ] do
        baseline = %{ExOSPolicy.baseline() | "grants" => grants}
        ExOSPolicy.set(ctx.policy, baseline: baseline, current: nil)
        name = "agent-#{System.unique_integer([:positive])}"
        {token, _added, completed} = connect!(ctx, name, false)
        assert looks(completed) == expected
        assert listed(ctx, name) == completed

        for operation <- @reads, {project, state} <- expected do
          input = %{"project" => project}

          input =
            if operation == "incus_instance_list", do: input, else: Map.put(input, "name", "web")

          answer = execute(token, operation, input)
          assert Map.has_key?(answer, "result") == (state == "working")
        end

        found = ids(search(token, %{"query" => "instance", "limit" => 20}))
        assert Enum.all?(@reads, &(&1 in found)) == "working" in Map.values(expected)
      end
    end

    test "comes from after the earlier token ended, in add and in list alike", ctx do
      {_, _, changes} = connect!(ctx, "claude", true)
      assert changes["allow_changes"] and looks(changes) == both("working")

      # exOS does not get the withdrawal of the changes.
      ExOSPolicy.set(ctx.policy, put: :held)
      {token, added, completed} = connect!(ctx, "claude", false)
      assert {added["withdrawal_outstanding"], looks(added)} == {false, both("working")}
      assert {completed["withdrawal_outstanding"], looks(completed)} == {true, both("waiting")}
      assert completed["allow_changes"] == false
      assert completed["token_id"] == added["token_id"]
      assert listed(ctx, "claude") == completed
      assert %{"error" => _} = execute(token, "incus_instance_list", %{"project" => "agents"})

      # It gets a later one, and the owner is told the same by both again.
      ExOSPolicy.set(ctx.policy, put: :answered)
      {token, _, completed} = connect!(ctx, "claude", false)
      assert {completed["withdrawal_outstanding"], looks(completed)} == {false, both("working")}

      assert Map.delete(listed(ctx, "claude"), "last_used_at") ==
               Map.delete(completed, "last_used_at")

      assert %{"result" => _} = execute(token, "incus_instance_list", %{"project" => "agents"})
    end

    test "waits for exOS only a while", ctx do
      {:ok, agents} = agents_process(ctx)
      :sys.suspend(agents)
      assert run(ctx, fn -> Macus.ExOS.OwnerGrantsDelivery.settle(ctx.state, 10) end) == :ok
      :sys.resume(agents)
      :ok = stop_supervised(Macus.ExOS.OwnerGrantsDelivery)
      assert run(ctx, fn -> Macus.ExOS.OwnerGrantsDelivery.settle(ctx.state) end) == :ok
      {_, _, completed} = connect!(ctx, "claude", false)
      assert looks(completed) == both("waiting")
    end
  end

  # What becomes of a create is exOS's work. Its stand-in follows exOS's rules and
  # is no evidence for exOS. These tests show what the owner's command brings
  # about there, and what the agent then gets through Macus.
  describe "when the owner closes a project" do
    setup ctx do
      StoreFixtures.projects!(ctx.state, ctx.uid, ["agents", "builds"])
      {:ok, _} = run(ctx, fn -> WorkloadRoutes.change(ctx.uid, "exos") end)
      [spec] = Macus.Control.child_specs(%Store{state: ctx.state, uid: ctx.uid, path: ""})
      start_supervised!(spec)

      vm = vm!(ctx, 50)
      policy = start_supervised!({ExOSPolicy, []})
      covered = fn -> AccessProgram.covered(vm) end
      ExOSIntake.set(ctx.intake, policy: policy, covered: covered)
      {intake, rules} = {ExOSIntake.handler(ctx.intake), ExOSPolicy.handler(policy)}

      handler = fn
        %{path: "/policy" <> _} = request -> rules.(request)
        request -> intake.(request)
      end

      client = Application.get_env(:macus, Macus.MCP.ExOS)[:client]
      options = [state: ctx.state, uid: ctx.uid, client: client, interval_ms: 3_600_000]
      start_supervised!({Macus.ExOS.OwnerGrantsDelivery, options})
      ctx = with_router(ctx, handler)

      until(fn ->
        match?(
          %{current_state: "confirmed", projects: ["agents", "builds"]},
          run(ctx, &ExOSAccess.list/0)
        )
      end)

      assert AccessProgram.covered(vm) == ["agents", "builds"]
      {token, _, _} = connect!(ctx, "claude", true)
      assert {@create, "builds"} in ExOSPolicy.allowed(policy, "agent:claude")
      Map.merge(ctx, %{vm: vm, policy: policy, handler: handler, token: token})
    end

    test "reads and creates there are refused, and the other works as before", ctx do
      for name <- ["agents", "builds"], do: assert(works?(ctx, name))
      assert %{"closed" => ["builds"], "closing" => []} = close!(ctx, ["agents"])
      assert works?(ctx, "agents")
      refute works?(ctx, "builds")

      {id, "awaiting_approval"} = stage(execute(ctx.token, @create, keyed("agents", "after")))
      assert is_binary(id)
      sent = length(ExOSIntake.submissions(ctx.intake))
      assert %{"error" => _} = execute(ctx.token, @create, keyed("builds", "after"))
      assert length(ExOSIntake.submissions(ctx.intake)) == sent
      assert listed(ctx, "claude")["projects"] == ["agents"]
      refute_received :incus_reached
    end

    test "a create that Incus has is made, and exOS cannot say how it ended", ctx do
      {id, _} = stage(execute(ctx.token, @create, keyed("builds", "web")))
      {open, _} = stage(execute(ctx.token, @create, keyed("agents", "web")))
      ExOSIntake.advance(ctx.intake, :approve)
      ExOSIntake.advance(ctx.intake, :submit)
      created = ExOSIntake.created(ctx.intake)
      assert ["agents", "builds"] = Enum.sort(for %{"project" => name} <- created, do: name)
      assert %{"closed" => ["builds"]} = close!(ctx, ["agents"])
      assert stage(execute(ctx.token, @create, keyed("builds", "web"))) == {id, "running"}
      ExOSIntake.advance(ctx.intake, :finish)
      assert stage(execute(ctx.token, @create, keyed("agents", "web"))) == {open, "succeeded"}

      assert %{"operation_error" => %{"error" => error}, "dispatched" => true} =
               execute(ctx.token, @create, keyed("builds", "web"))

      assert %{"execution_id" => ^id, "stage" => "indeterminate"} = error["governance"]
      assert error["message"] =~ "It is not known whether the instance was created."
      refute error["message"] =~ "Nothing was created."

      # The agent cannot look there any more, so it has to know whom to ask.
      refute works?(ctx, "builds")
      assert error["message"] =~ "If you cannot read that project any more, ask the owner."
      assert ExOSIntake.created(ctx.intake) == created

      # Macus asked exOS for nothing but the policy and what the agent wanted.
      paths = for %{method: method, path: path} <- requests(ctx), do: {method, path}
      assert Enum.uniq(for {method, _} <- paths, do: method) -- ["GET", "POST", "PUT"] == []
      assert for({"PUT", path} <- paths, path != "/policy/owner-grants", do: path) == []

      assert for(
               {"POST", path} <- paths,
               path not in ["/executions", "/catalog/search"],
               do: path
             ) == []
    end

    test "an approved create that was not sent ends as not submitted", ctx do
      assert {id, "awaiting_approval"} =
               stage(execute(ctx.token, @create, keyed("builds", "web")))

      ExOSIntake.advance(ctx.intake, :approve)

      # exOS does not get the new grants, so only Incus is there to refuse it.
      ExOSPolicy.set(ctx.policy, put: :held)
      close_waiting_for!(ctx, "exos")
      assert AccessProgram.covered(ctx.vm) == ["agents"]
      assert {@create, "builds"} in ExOSPolicy.allowed(ctx.policy, "agent:claude")
      ExOSIntake.advance(ctx.intake, :submit)

      # The background check can finish the close before another command arrives.
      ExOSPolicy.set(ctx.policy, put: :answered)
      run(ctx, fn -> Macus.ExOS.OwnerGrantsDelivery.settle(ctx.state) end)
      until(fn -> closing(ctx) == [] end)
      refute {@create, "builds"} in ExOSPolicy.allowed(ctx.policy, "agent:claude")
      assert %{"closed" => [], "closing" => []} = close!(ctx, ["agents"])
      assert withheld(ctx) == {id, "provider_refused"}
      assert ExOSIntake.created(ctx.intake) == []
    end

    test "a create that waits can no longer be approved, also before Incus knows", ctx do
      assert {id, "awaiting_approval"} =
               stage(execute(ctx.token, @create, keyed("builds", "web")))

      AccessProgram.available(ctx.vm, false)
      close_waiting_for!(ctx, "incus")
      assert AccessProgram.covered(ctx.vm) == ["agents", "builds"]
      refute {@create, "builds"} in ExOSPolicy.allowed(ctx.policy, "agent:claude")
      ExOSIntake.advance(ctx.intake, :approve)
      ExOSIntake.advance(ctx.intake, :submit)
      assert withheld(ctx) == {id, "not_permitted"}
      assert ExOSIntake.created(ctx.intake) == []
    end

    test "nothing is signed for the agent until exOS has confirmed it", ctx do
      ExOSPolicy.set(ctx.policy, put: :held)
      waiting = close_waiting_for!(ctx, "exos")
      assert AccessProgram.covered(ctx.vm) == ["agents"]
      assert {@create, "builds"} in ExOSPolicy.allowed(ctx.policy, "agent:claude")

      agents = fn ->
        for %{claims: %{"principal" => "agent:" <> _}} = r <- requests(ctx), do: r
      end

      sent = length(agents.())
      for name <- ["agents", "builds"], do: refute(works?(ctx, name))
      assert %{"error" => _} = execute(ctx.token, @create, keyed("agents", "web"))
      assert length(agents.()) == sent

      # The owner sees it in the list of agents.
      assert {200, %{"clients" => [client], "closing" => ^waiting}} =
               owner(ctx, "GET", %{}, "/control/agent-clients")

      assert client["withdrawal_outstanding"] and client["allow_changes"]

      assert {200, %{"projects" => ["agents"], "closing" => ^waiting}} =
               owner(ctx, "GET", %{}, "/control/agent-projects")
    end
  end

  def seed(key), do: {:ok, %{host_id: "host-1", gateway: "macus", keys: [key]}}

  # Either worker may still be busy when the first command returns. Keep
  # one side blocked and require the exact reply once the other confirms.
  defp close_waiting_for!(ctx, side) do
    put_env(Macus.Access.Closing, wait_ms: 0)
    expected = [%{"project" => "builds", "waiting_for" => [side]}]
    both = [%{"project" => "builds", "waiting_for" => ["incus", "exos"]}]
    assert %{"closed" => [], "closing" => pending} = close!(ctx, ["agents"])
    assert pending in [expected, both]
    until(fn -> closing(ctx) == expected end)
    assert %{"closed" => [], "closing" => ^expected} = close!(ctx, ["agents"])
    expected
  end

  defp closing(ctx) do
    {200, %{"projects" => ["agents"], "closing" => pending}} =
      owner(ctx, "GET", %{}, "/control/agent-projects")

    pending
  end

  defp close!(ctx, names) do
    {200, answer} = owner(ctx, "POST", %{"projects" => names}, "/control/agent-projects")
    assert answer["projects"] == names
    answer
  end

  # The VM behind the daemon's socket, and the process that sends it the list.
  defp vm!(ctx, interval) do
    {:ok, key} = Key.load(ctx.state, ctx.uid)
    vm = start_supervised!(%{id: :vm, start: {AccessProgram, :start_link, [key]}})
    path = Configuration.runtime_socket(ctx.state)
    handler = &AccessProgram.answer(vm, &1)
    start_supervised!({HTTPFixture, transport: :gen_tcp, path: path, handler: handler})
    {:ok, client} = Macus.Runtime.Client.new(ctx.state, ctx.uid)
    seed = {__MODULE__, :seed, [key]}
    opts = [state: ctx.state, client: client, seed: seed, interval_ms: interval]
    start_supervised!({Macus.Incus.Access.Delivery, opts})
    vm
  end

  # The agent's create in `builds`, which ended without being sent.
  defp withheld(ctx) do
    assert %{"operation_error" => %{"error" => %{"governance" => governance}}} =
             execute(ctx.token, @create, keyed("builds", "web"))

    assert governance["stage"] == "not_submitted"
    {governance["execution_id"], governance["reason"]}
  end

  # Whether the agent gets each of the three reads there.
  defp works?(ctx, project) do
    answers =
      for operation <- @reads do
        input = %{"project" => project}

        input =
          if operation == "incus_instance_list", do: input, else: Map.put(input, "name", "web")

        Map.has_key?(execute(ctx.token, operation, input), "result")
      end

    assert [same] = Enum.uniq(answers)
    same
  end

  defp keyed(project, name) do
    %{
      "project" => project,
      "name" => name,
      "image" => %{"alias" => "debian/13"},
      "idempotency_key" => project <> name
    }
  end

  # What `macus mcp client add` does. Returns the token and the client in both answers.
  defp connect!(ctx, name, changes) do
    # As an agent that has every project from before.
    StoreFixtures.had!(ctx.state, ctx.uid, name)
    body = %{"name" => name, "allow_changes" => changes}

    {201, %{"token" => token, "client" => added}} =
      owner(ctx, "POST", body, "/control/agent-clients")

    {200, %{"client" => completed}} =
      owner(
        ctx,
        "POST",
        %{"token_id" => added["token_id"]},
        "/control/agent-clients/#{name}/complete"
      )

    {token, added, completed}
  end

  defp listed(ctx, name) do
    {200, %{"clients" => clients}} = owner(ctx, "GET", %{}, "/control/agent-clients")
    [client] = Enum.filter(clients, &(&1["name"] == name))
    client
  end

  defp looks(client), do: Map.new(client["project_access"], &{&1["project"], &1["look"]})
  defp both(state), do: %{"agents" => state, "builds" => state}

  # Keep the two GETs specific to the owner request. A look-only add can
  # issue its token without running the background grant reconciler.
  defp change_during_reads!(ctx, final, damage \\ nil) do
    :ok = stop_supervised(Macus.ExOS.OwnerGrantsDelivery)
    reads = :atomics.new(1, [])

    replace_router!(ctx, fn req ->
      reply = ctx.handler.(req)

      if req.method == "GET" and req.path == "/policy" do
        count = :atomics.add_get(reads, 1, 1)

        if count <= 2 do
          routes = if count == 2 and final == "direct", do: ["direct"], else: ["direct", "exos"]

          for route <- routes do
            {:ok, _} = run(ctx, fn -> WorkloadRoutes.change(ctx.uid, route) end)
          end

          if count == 2 and damage != nil, do: File.write!(damage, "{}")
        end
      end

      reply
    end)

    reads
  end

  defp agents_process(ctx) do
    key = {Macus.ExOS.OwnerGrantsDelivery, Configuration.gateway_dir(ctx.state)}
    [{pid, _}] = Registry.lookup(Store.registry(), key)
    {:ok, pid}
  end

  describe "without the reader key" do
    setup ctx do
      exos(ctx)
      look = agent!(ctx, "look", false)
      none = %{"state" => "absent", "reader_key_id" => nil, "host_id" => nil}
      :ok = Identity.settle(ctx.state, ctx.uid, none)
      %{next_reader_key: id, host_id: host} = Identity.status(ctx.state, ctx.uid)

      :ok =
        Identity.settle(ctx.state, ctx.uid, %{none | "reader_key_id" => id, "host_id" => host})

      Map.merge(ctx, %{look: look, key_file: ReaderKey.path(ctx.state, id)})
    end

    test "exOS gets no search and no submission, and host operations go on", ctx do
      change = agent!(ctx, "change", true)
      # With the key everything works.
      assert %{"result" => _} = execute(ctx.look, "incus_instance_list", %{})
      refute Map.has_key?(search(ctx.look, %{"query" => "instance"}), "unavailable")
      both = both!(ctx)
      before = length(ExOSRouter.requests(ctx.router))
      File.rename!(ctx.key_file, ctx.key_file <> ".away")

      for damage <- [fn -> :ok end, fn -> File.write!(ctx.key_file, "{}") end] do
        damage.()

        for token <- [ctx.look, change, both] do
          assert %{"unavailable" => [entry]} = search(token, %{"query" => "runtime status"})
          assert %{"code" => "exos_unavailable", "reason" => "reader_key_missing"} = entry
          assert entry["message"] =~ "exOS was not searched"
          assert %{"error" => error} = execute(token, "incus_instance_list", %{})
          assert %{"kind" => "not_ready", "dispatched" => false} = error
          assert error["details"]["reason"] == "reader_key_missing"
        end

        create = Map.put(create(), "idempotency_key", "k")
        assert %{"error" => %{"dispatched" => false} = error} = execute(change, @create, create)
        assert %{"reason" => "reader_key_missing"} = error["details"]
        # Another call with this key may have been sent, and only the owner can help.
        assert error["message"] =~ "the owner has to decide first"
        assert error["message"] =~ "Another call with this idempotency_key may have been"
        refute error["message"] =~ "shortly"
        assert "macus_runtime_status" in ids(search(both, %{"query" => "runtime status"}))
        assert not_ended?(host(both))
      end

      assert length(ExOSRouter.requests(ctx.router)) == before
      refute_received :incus_reached

      File.rename!(ctx.key_file <> ".away", ctx.key_file)
      assert %{"result" => _} = execute(ctx.look, "incus_instance_list", %{})
    end

    test "the switch waits for the key", ctx do
      switch!(ctx, "direct")
      StoreFixtures.projects!(ctx.state, ctx.uid)
      assert :reader_key not in Macus.ExOS.Switch.missing(ctx.state)
      File.rm!(ctx.key_file)
      assert :reader_key in Macus.ExOS.Switch.missing(ctx.state)
    end

    test "the switch names another problem than the key as what it is", ctx do
      switch!(ctx, "direct")
      StoreFixtures.projects!(ctx.state, ctx.uid)
      key = {SeedDelivery, Configuration.gateway_dir(ctx.state)}
      {:ok, _} = Registry.register(Store.registry(), key, nil)

      # The reader key is in order each time.
      for {problem, code, text} <- [
            {:other_host, :other_host, "belongs to another Macus installation"},
            {:host_unknown, :host_unknown, "a host that Macus does not know"},
            {{:signing_key, :missing}, :signing_key, "signs its requests to exOS"}
          ] do
        Registry.update_value(Store.registry(), key, fn _ -> {{:problem, problem}, :unknown} end)
        missing = Macus.ExOS.Switch.missing(ctx.state)
        assert code in missing
        refute :reader_key in missing
        assert Macus.ExOS.Switch.describe(code) =~ text
      end
    end
  end

  # Design decision 8 of `deliver-exos-baseline`: neither public health nor any answer to a
  # token has a part of what the owner is told about the list for exOS.
  for route <- ["direct", "exos"] do
    test "no answer to a token says anything about the list for exOS: #{route}", ctx do
      StoreFixtures.projects!(ctx.state, ctx.uid, ["secret-a", "secret-b"])

      if unquote(route) == "exos",
        do: {:ok, 1} = run(ctx, fn -> WorkloadRoutes.change(ctx.uid, "exos") end)

      token = agent!(ctx, "claude", false)
      every = token!(ctx, "ci", Macus.Auth.Token.scopes())
      {vm, program} = appliance!(ctx)

      owner = fn ->
        Store.run(ctx.state, fn -> Macus.ExOS.Baseline.Status.show(ctx.state, ctx.uid) end)
      end

      assert %{"state" => "active", "projects" => ["secret-a", "secret-b"]} = owner.()
      fine = answers([token, every])
      # These are whole answers, and not the same refusal twice.
      assert for({200, body} <- fine, body =~ "runtime", do: body) |> length() > 4

      # Now almost everything is wrong.
      names = %{"projects" => %{"secret-b" => ["grants/secret-entry"]}}

      run(ctx, fn ->
        {:ok, ["secret-a"]} = Projects.set(ctx.uid, ["secret-a"])

        Macus.Repo.transaction(fn ->
          Macus.Store.OwnerGrants.seen!(7, "sha256:7", names)
        end)
      end)

      AccessProgram.change(program, skip: %{"secret-a" => "missing"})

      for change <- [[], [report: nil], [supported: false], [get: %{status: 503, body: %{}}]] do
        BaselineAppliance.set!(vm, change)
        shown = owner.()
        text = Jason.encode!(shown)
        assert text =~ "secret-b is closed to your agents" and text =~ "grants/secret-entry"
        assert answers([token, every]) == fine
      end

      for {_status, body} <- fine,
          word <- ["secret", "baseline", "your list", "exos_baseline"],
          do: refute(body =~ word)
    end
  end

  # What a token gets from the runtime and from `/mcp`, byte for byte.
  defp answers(tokens) do
    runtime =
      for token <- tokens, path <- ~w(status health config) do
        conn =
          Plug.Test.conn(:get, "/runtime/" <> path)
          |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
          |> MacusWeb.Endpoint.call(MacusWeb.Endpoint.init([]))

        {conn.status, conn.resp_body}
      end

    host = &%{"cassette" => "macus", "operation_id" => &1, "input" => %{}}

    calls =
      for(words <- ["runtime", "project", "exOS"], do: {"search", %{"query" => words}}) ++
        for operation <- ["macus_runtime_status", "macus_runtime_health"],
            do: {"execute", host.(operation)}

    mcp =
      for token <- tokens, {name, arguments} <- calls do
        params = %{"name" => name, "arguments" => arguments}
        conn = posted("tools/call", params, token, name)
        {conn.status, conn.resp_body}
      end

    tools = for token <- tokens, do: posted("tools/list", %{}, token, nil)
    runtime ++ mcp ++ for(conn <- tools, do: {conn.status, conn.resp_body})
  end

  # An appliance on which exOS uses the list, and the certificate covers the projects.
  defp appliance!(ctx) do
    {:ok, key} = Key.load(ctx.state, ctx.uid)
    program = start_supervised!(%{id: :vm, start: {AccessProgram, :start_link, [key]}})
    vm = BaselineAppliance.start!(ctx.state, &AccessProgram.answer(program, &1))
    seed = BaselineAppliance.get(vm, :seed)
    BaselineAppliance.set!(vm, seed: Map.put(seed, "state", "installed"))
    BaselineAppliance.run!(vm, "vz")
    run(ctx, fn -> Macus.Store.ExOSIdentity.adopt_host!("vz") end)
    {:ok, client} = Macus.Runtime.Client.new(ctx.state, ctx.uid)
    opts = [client: client, interval_ms: 3_600_000]
    access = opts ++ [state: ctx.state, seed: {__MODULE__, :seed, [key]}]
    start_supervised!({Macus.Incus.Access.Delivery, access})
    until(fn -> AccessProgram.covered(program) != [] end)
    name = {SeedDelivery, Configuration.gateway_dir(ctx.state)}

    deliver = [
      seed: {__MODULE__, :no_seed, []},
      compare: {__MODULE__, :same_host, []},
      baseline: {Macus.ExOS.BaselineDelivery, :bring_in_line, [ctx.state]},
      name: {:via, Registry, {Store.registry(), name}}
    ]

    pid = start_supervised!({SeedDelivery, opts ++ deliver})
    :sys.get_state(pid)
    BaselineAppliance.look(vm)
    {vm, program}
  end

  def no_seed, do: :error
  def same_host(_installed), do: :ok

  describe "the owner's switch and rollback" do
    setup ctx do
      StoreFixtures.projects!(ctx.state, ctx.uid)
      [spec] = Macus.Control.child_specs(%Store{state: ctx.state, uid: ctx.uid, path: ""})
      start_supervised!(spec)
      look = agent!(ctx, "look", false)
      change = agent!(ctx, "change", true)
      built!()
      gate(wait_ms: 3_600_000, grace_ms: 3_600_000)
      Map.merge(ctx, %{look: look, change: change})
    end

    test "refuses the switch on every Macus of today, whatever is in place", ctx do
      Application.delete_env(:macus, Macus.ExOS.Switch)
      # exOS runs and answers, and the projects are named.
      codes =
        ~w(incus_connection exos_baseline reader_key instance_reads owner_approvals project_requests
           journal_checkpoint live_data app_texts)

      assert missing(ctx) == codes
      refused!(ctx, "This Macus does not let exOS use Incus yet.")
      refused!(ctx, "exOS does not use your present list of projects for agents yet.")
      refused!(ctx, "You cannot answer yet when an agent asks you for a project.")
      refused!(ctx, "Macus has not verified exOS's journal yet.")
      refused!(ctx, "The Macus app would still describe what agents could do before the switch.")

      # An unreadable policy is a reply, but cannot satisfy the switch.
      invalid = %{"grants" => [%{"projects" => ["private-name"]}]}
      reply = %{"target" => "vz", "baseline" => %{"document" => invalid}}
      replace_router!(ctx, fn _ -> {200, [], Jason.encode!(reply)} end)
      assert missing(ctx) == ["exos_policy" | codes]
      assert {200, status} = owner(ctx, "GET", %{})
      refute Jason.encode!(status) =~ "private-name"
      refused!(ctx, "Macus cannot read the policy that exOS returned.")

      # Each of the others is named too, before the first of these.
      replace_router!(ctx, fn _request -> :close end)
      assert missing(ctx) == ["exos_answers" | codes]
      put_env(Macus.MCP.ExOS, [])
      assert missing(ctx) == ["exos_connection" | codes]
      refused!(ctx, "This Macus is not connected to exOS.")

      # No request was interrupted for it.
      hold_incus!()
      call = begin(ctx.look, "incus_instance_list", %{})
      refused!(ctx, "nothing was changed")
      release(call)
      assert %{"operation_error" => _} = answer(call)
    end

    test "refuses the switch until exOS can use Incus in every project", ctx do
      Application.delete_env(:macus, Macus.ExOS.Switch)
      StoreFixtures.projects!(ctx.state, ctx.uid, ["agents", "builds"])
      vm = vm!(ctx, 50)
      until(fn -> "incus_access" not in missing(ctx) end)
      refute "incus_connection" in missing(ctx)

      for {name, value, text} <- [
            {:skip, %{"builds" => "unrestricted"}, "macus doctor says why"},
            {:mode, 503, "macus doctor says why"},
            {:damaged, [1], "macus doctor says why"}
          ] do
        whole = AccessProgram.get(vm, name)
        AccessProgram.change(vm, [{name, value}])
        assert "incus_access" in missing(ctx)
        refused!(ctx, text)
        AccessProgram.change(vm, [{name, whole}])
        until(fn -> "incus_access" not in missing(ctx) end)
      end

      # A list that was not sent since the VM started covers nothing.
      AccessProgram.change(vm, answer: :dropped)
      AccessProgram.restart(vm)
      assert "incus_access" in missing(ctx)
    end

    test "refuses the switch until exOS uses the list with every project", ctx do
      Application.delete_env(:macus, Macus.ExOS.Switch)
      StoreFixtures.projects!(ctx.state, ctx.uid, ["agents", "builds"])
      {vm, _program} = appliance!(ctx)
      refute "exos_baseline" in missing(ctx)
      refute "incus_access" in missing(ctx)
      bytes = BaselineAppliance.get(vm, :file)

      refused =
        BaselineAppliance.fixture("refused", %{
          ["target"] => "vz",
          ["document", "sha256"] => BaselineAppliance.sha256(bytes)
        })

      for broken <- [
            # exOS has not read it, or refuses it.
            [report: nil],
            [report: refused],
            # It is gone, or nobody says.
            [file: nil],
            [get: %{status: 503, body: %{}}],
            [supported: false]
          ] do
        whole = for {name, _} <- broken, do: {name, BaselineAppliance.get(vm, name)}
        BaselineAppliance.set!(vm, broken)
        assert "exos_baseline" in missing(ctx)
        refused!(ctx, "exOS does not use your present list of projects for agents yet.")
        BaselineAppliance.set!(vm, whole)
        refute "exos_baseline" in missing(ctx)
      end

      # Another project, which the last list does not have.
      StoreFixtures.projects!(ctx.state, ctx.uid, ["agents", "builds", "more"])
      assert "exos_baseline" in missing(ctx)
      refused!(ctx, "macus doctor says why")
    end

    test "refuses the switch without projects", ctx do
      put_env(Macus.ExOS.Switch, [])

      Store.run(ctx.state, fn ->
        owner = Macus.Store.Actor.owner(ctx.uid)

        for project <- Macus.Repo.all(Macus.Access.Project),
            do: {:ok, _} = Macus.Store.Governed.transition(project, owner, "remove")
      end)

      assert ["agent_projects" | _] = missing(ctx)
      # The store checks it once more in the transaction of the change.
      built!()
      refused!(ctx, "You have not named the projects that agents may use.")
    end

    test "refuses the switch if an agent would get a project that is not its own", ctx do
      put_env(Macus.ExOS.Switch, [])
      refute "own_projects" in missing(ctx)

      grant = fn state, projects ->
        Store.run(ctx.state, fn ->
          Macus.Repo.insert!(%Macus.Access.Grant{
            principal: "agent:claude",
            access: "look",
            operations: ["incus_instance_get"],
            projects: projects,
            route_count: 0,
            current_state: state
          })
        end)
      end

      # What is withdrawn already is no access.
      withdrawing = grant.("withdrawing", ["agents"])
      refute "own_projects" in missing(ctx)

      Store.run(ctx.state, fn ->
        Macus.Access.Grants.move!(withdrawing, Macus.Store.Actor.system(), "confirm")
      end)

      grant.("active", ["agents"])
      assert ["own_projects" | _] = missing(ctx)
      # The store checks it once more in the transaction of the change.
      built!()
      refused!(ctx, "An agent would get a project at exOS that you did not give to it.")
    end

    test "gives no token more than it had, at any change", ctx do
      assert control(ctx, "exos") ==
               {200, %{"route" => "exos", "changed" => true, "cancelled" => false, "ended" => 0}}

      assert control(ctx, "exos") ==
               {200, %{"route" => "exos", "changed" => false, "cancelled" => false, "ended" => 0}}

      assert missing(ctx) == []

      for token <- [ctx.look, ctx.change] do
        assert %{"result" => _} = execute(token, "incus_instance_list", %{})
        assert %{"error" => %{"kind" => "not_found"}} = execute(token, @create, create())
      end

      assert control(ctx, "elsewhere") |> elem(0) == 400
      # Nothing is needed for a rollback.
      put_env(Macus.ExOS.Switch, [])
      through = agent!(ctx, "through", false)
      sent = length(requests(ctx))
      assert {200, %{"route" => "direct", "changed" => true}} = control(ctx, "direct")

      for token <- [ctx.look, ctx.change, through],
          operation <- ["incus_instance_list", @create] do
        assert %{"error" => %{"details" => %{"code" => "access_ended"}}} =
                 execute(token, operation, %{})
      end

      assert length(requests(ctx)) == sent
      refute_received :incus_reached
      again = agent!(ctx, "look", false)
      assert %{"operation_error" => _} = execute(again, "incus_instance_list", %{})
      assert_received :incus_reached

      built!()
      StoreFixtures.withdrawn!(ctx.state)
      assert {200, %{"changed" => true}} = control(ctx, "exos")

      for token <- [ctx.look, ctx.change, through, again],
          do: assert(%{"error" => _} = execute(token, @create, create()))

      assert ExOSIntake.created(ctx.intake) == []
      refute_received :incus_reached
    end

    test "changes nothing without the owner's confirmation", ctx do
      for unconfirmed <- [%{}, %{"confirm" => false}, %{"confirm" => "true"}] do
        # Both for the switch and, as when another command was faster, back.
        for {from, to} <- [{"direct", "exos"}, {"exos", "direct"}] do
          {200, _} = control(ctx, from)
          before = run(ctx, &WorkloadRoutes.count/0)
          body = Map.put(unconfirmed, "route", to)
          assert {400, %{"error" => %{"message" => message}}} = owner(ctx, "POST", body)
          assert message =~ "it was not confirmed. Nothing was changed"
          assert run(ctx, &WorkloadRoutes.count/0) == before
          # On that route already, there is nothing to confirm.
          assert {200, %{"changed" => false}} =
                   owner(ctx, "POST", Map.put(unconfirmed, "route", from))
        end
      end
    end

    test "keeps agents direct after a rollback, also when a switch still waited", ctx do
      hold_incus!()
      call = begin(ctx.look, "incus_instance_list", %{})
      switch = Task.async(fn -> control(ctx, "exos") end)
      closed!(ctx.look)
      assert {200, %{"route" => "direct", "changing_to" => "exos"}} = owner(ctx, "GET", %{})

      # Agents still use the direct path, but not for good.
      assert {409, %{"error" => %{"message" => message}}} = control(ctx, "exos")
      assert message =~ "Another command is changing how agents reach instances"
      assert {409, _} = owner(ctx, "POST", %{"route" => "direct"})

      assert {200, %{"route" => "direct", "changed" => false, "cancelled" => true}} =
               control(ctx, "direct")

      assert {409, %{"error" => %{"message" => message}}} = Task.await(switch, 60_000)
      assert message =~ "The switch to exOS was cancelled. Agents stay on the direct path"

      release(call)
      assert %{"operation_error" => _} = answer(call)
      assert {200, %{"route" => "direct", "changing_to" => nil}} = owner(ctx, "GET", %{})
      assert run(ctx, &WorkloadRoutes.count/0) == 0
      # The tokens keep their access.
      again = begin(ctx.look, "incus_instance_list", %{})
      release(again)
      assert %{"operation_error" => _} = answer(again)
    end

    test "keeps agents direct after a rollback, also when a switch still checked", ctx do
      put_env(Macus.ExOS.Switch, missing: {__MODULE__, :checking, [self()]})
      switch = Task.async(fn -> control(ctx, "exos") end)
      assert_receive {:checking, checking}, 60_000
      built!()

      assert {200, %{"changed" => false, "cancelled" => false}} = control(ctx, "direct")
      send(checking, :release)
      assert {409, %{"error" => %{"message" => message}}} = Task.await(switch, 60_000)
      assert message =~ "The switch to exOS was cancelled"
      assert run(ctx, &WorkloadRoutes.current/0) == "direct"
    end

    test "a search takes the path that agents have when it is admitted", ctx do
      look = agent!(ctx, "look", false)
      {:ok, bearer} = Macus.Auth.Bearer.verify(look)
      fields = Map.take(bearer, [:principal, :owner_key, :scopes, :claims])
      context = struct!(TamaMCP.Context, Map.put(fields, :request_id, 1))

      # Each tool on the other path: its request arrived before the change.
      asked = fn tool, arguments ->
        {:ok, response} = tool.call(Map.put(arguments, "query", "instance"), context)
        response.structured_content
      end

      direct = asked.(Macus.MCP.Tools.Search, %{})
      assert [_ | _] = direct["results"]
      assert asked.(Macus.MCP.Tools.ExOSSearch, %{}) == direct

      {200, _} = control(ctx, "exos")
      exos = asked.(Macus.MCP.Tools.ExOSSearch, %{})
      assert exos != direct
      assert asked.(Macus.MCP.Tools.Search, %{}) == exos

      # The answer of the direct tool cannot say that exOS is missing.
      replace_router!(ctx, fn _request -> :close end)
      assert %{"unavailable" => [_]} = asked.(Macus.MCP.Tools.ExOSSearch, %{})
      assert code(asked.(Macus.MCP.Tools.Search, %{})) == "route_changing"
    end

    test "lets a running command end on its path before the switch", ctx do
      hold_incus!()
      input = %{"instance" => "web", "command" => ["sleep", "60"], "timeout_seconds" => 60}
      command = begin(ctx.change, "incus_instance_exec", input)
      switch = Task.async(fn -> control(ctx, "exos") end)
      closed!(ctx.look)

      # A new request runs on neither path, and one that needs none still runs.
      for answer <- [
            execute(ctx.look, "incus_instance_list", %{}),
            search(ctx.look, %{"query" => "instance"})
          ] do
        assert %{"error" => error} = answer
        assert %{"kind" => "not_ready", "dispatched" => false} = error
        assert error["message"] =~ "Nothing was run. Try again shortly."
      end

      assert code(host(ctx.look)) != "route_changing"
      assert Task.yield(switch, 0) == nil
      assert run(ctx, &WorkloadRoutes.current/0) == "direct"

      release(command)
      assert %{"operation_error" => _} = answer(command)

      assert Task.await(switch, 60_000) ==
               {200, %{"route" => "exos", "changed" => true, "cancelled" => false, "ended" => 0}}

      # exOS never saw the command, nor the requests that were refused.
      assert ExOSIntake.submissions(ctx.intake) == []
      assert %{"result" => _} = execute(ctx.look, "incus_instance_list", %{})
      assert length(ExOSIntake.submissions(ctx.intake)) == 1
      refute_received {:incus, _}
    end

    test "ends a command that takes too long, and says that it may have run", ctx do
      hold_incus!()
      input = %{"instance" => "web", "command" => ["sleep", "300"], "timeout_seconds" => 300}
      command = begin(ctx.change, "incus_instance_exec", input)
      ref = Process.monitor(command.worker)
      gate(wait_ms: 0, grace_ms: 3_600_000)

      assert control(ctx, "exos") ==
               {200, %{"route" => "exos", "changed" => true, "cancelled" => false, "ended" => 1}}

      assert_received {:DOWN, ^ref, _, _, :killed}

      assert %{"error" => error} = answer(command)
      assert %{"kind" => "dispatch_failed", "dispatched" => true} = error
      assert error["message"] =~ "The operation may have taken effect."
      assert error["details"] == %{"code" => "route_changing"}
      assert ExOSIntake.submissions(ctx.intake) == []
    end

    test "never sends a waiting create to the other path", ctx do
      {200, _} = control(ctx, "exos")
      change = agent!(ctx, "change", true)
      # One waits for the owner after its call has returned.
      keyed = Map.put(create(), "idempotency_key", "first")
      assert {_id, "awaiting_approval"} = stage(execute(change, @create, keyed))
      # The call of the other one still waits for exOS.
      ExOSIntake.set(ctx.intake, waiting: "recorded", submitted: self())
      other = Map.put(create(), "idempotency_key", "second")
      call = Task.async(fn -> execute(change, @create, other) end)
      asked!(ctx, "/executions/")

      gate(wait_ms: 0, grace_ms: 3_600_000)

      assert {200, %{"changed" => true, "cancelled" => false, "ended" => 1}} =
               control(ctx, "direct")

      assert %{"error" => error} = Task.await(call, 60_000)
      assert %{"kind" => "dispatch_failed", "dispatched" => true} = error
      assert error["message"] =~ "It is not known whether the instance was created."
      refute error["message"] =~ "idempotency_key"
      assert %{"execution" => %{"stage" => "recorded"}} = error["details"]

      # Asking again reaches neither path, and neither does the owner's agent
      # once it is connected again: its create is a new one.
      for input <- [keyed, other],
          do: assert(code(execute(change, @create, input)) == "access_ended")

      assert length(ExOSIntake.submissions(ctx.intake)) == 2
      assert ExOSIntake.created(ctx.intake) == []
      refute_received :incus_reached
    end

    test "ends a read through exOS at a rollback", ctx do
      {200, _} = control(ctx, "exos")
      ExOSIntake.set(ctx.intake, answer: {:late, 1_000_000})
      call = Task.async(fn -> execute(ctx.look, "incus_instance_list", %{}) end)
      asked!(ctx, "/executions/")
      gate(wait_ms: 0, grace_ms: 3_600_000)
      assert {200, %{"ended" => 1}} = control(ctx, "direct")
      assert %{"error" => %{"message" => message}} = Task.await(call, 60_000)
      assert message =~ "Nothing was changed."
      refute_received :incus_reached
    end

    test "a rollback works without exOS", ctx do
      {200, _} = control(ctx, "exos")
      :ok = stop_supervised(ExOSRouter)
      assert {200, %{"changed" => true}} = control(ctx, "direct")
      assert code(execute(ctx.look, "incus_instance_list", %{})) == "access_ended"
    end
  end

  test "the client that forwards requests also brings the grants in line", ctx do
    gateway = struct(Macus.Gateway, state: ctx.state, uid: ctx.uid)
    assert [spec] = Macus.ExOS.OwnerGrantsDelivery.child_specs(gateway)
    # It has nothing to do on the direct route.
    start_supervised!(spec)
    assert ExOSRouter.requests(ctx.router) == []
  end

  test "an unknown route runs nothing", ctx do
    # A verifier that needs no store, and a state whose store is gone.
    put_env(Macus.MCP.Authorization, verifier: {__MODULE__, :verify, []})
    :ok = stop_supervised({Macus.Repo, Configuration.gateway_dir(ctx.state)})
    assert Macus.MCP.Route.current() == :unknown

    for answer <- [
          execute("any", "incus_instance_list", %{}),
          search("any", %{"query" => "status"})
        ],
        do: assert(%{"error" => %{"kind" => "not_ready", "dispatched" => false}} = answer)

    refute_received :incus_reached
    assert ExOSRouter.requests(ctx.router) == []
  end

  def verify(_token) do
    {:ok, %{principal: "owner", owner_key: "k", scopes: ["incus.read"], expires_at: nil}}
  end

  defp exos(ctx), do: switch!(ctx, "exos")

  # As if everything that the switch needs were built and in place.
  defp built!, do: put_env(Macus.ExOS.Switch, missing: {__MODULE__, :nothing, []})
  def nothing(_state), do: []

  def checking(_state, test) do
    send(test, {:checking, self()})
    receive do: (:release -> [])
  end

  defp gate(times), do: put_env(Macus.Store.RouteGate, times)

  defp control(ctx, route), do: owner(ctx, "POST", %{"route" => route, "confirm" => true})

  defp missing(ctx) do
    {200, %{"missing" => missing}} = owner(ctx, "GET", %{})
    for %{"code" => code, "message" => <<_, _::binary>>} <- missing, do: code
  end

  defp refused!(ctx, reason) do
    before = run(ctx, fn -> {WorkloadRoutes.current(), WorkloadRoutes.count()} end)
    assert {409, %{"error" => %{"code" => "conflict", "message" => said}}} = control(ctx, "exos")
    assert said =~ "nothing was changed"
    assert said =~ reason
    assert run(ctx, fn -> {WorkloadRoutes.current(), WorkloadRoutes.count()} end) == before
  end

  defp owner(ctx, method, body, route \\ "/control/agent-route") do
    path = Macus.Control.path(ctx.state)
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])
    body = Jason.encode!(body)

    :ok =
      :gen_tcp.send(socket, [
        "#{method} #{route} HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n",
        "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n\r\n",
        body
      ])

    ["HTTP/1.1 " <> <<status::binary-size(3)>> <> _, answer] =
      socket |> received("") |> String.split("\r\n\r\n", parts: 2)

    {String.to_integer(status), Jason.decode!(answer)}
  end

  defp received(socket, read) do
    case :gen_tcp.recv(socket, 0, 60_000) do
      {:ok, data} -> received(socket, read <> data)
      {:error, :closed} -> read
    end
  end

  # Macus's own executors stop before Incus until the test lets them go on.
  defp hold_incus! do
    config = Application.get_env(:macus, IncusHost)
    put_env(IncusHost, Keyword.put(config, :ready, {__MODULE__, :held, [self()]}))
  end

  def held(test) do
    send(test, {:incus, self()})
    receive do: (:release -> false)
  end

  defp begin(token, operation, input) do
    task = Task.async(fn -> execute(token, operation, input) end)
    assert_receive {:incus, worker}, 60_000
    %{task: task, worker: worker}
  end

  defp release(call), do: send(call.worker, :release)
  defp answer(call), do: Task.await(call.task, 60_000)
  defp code(answer), do: get_in(answer, ["error", "details", "code"])

  defp create, do: %{"project" => "agents", "name" => "web", "image" => %{"alias" => "debian/13"}}

  defp host(token) do
    call = %{"cassette" => "macus", "operation_id" => "macus_runtime_status", "input" => %{}}
    tool("execute", call, token)
  end

  # An agent sees that no request is admitted. A search holds nothing.
  defp closed!(token),
    do: until(fn -> code(search(token, %{"query" => "instance"})) == "route_changing" end)

  defp asked!(ctx, path),
    do: until(fn -> Enum.any?(requests(ctx), &String.starts_with?(&1.path, path)) end)

  defp until(check, left \\ 6_000) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("it did not happen")
      true -> Process.sleep(10) && until(check, left - 1)
    end
  end

  # One token that sees both sources, as an agent with host access has.
  defp both!(ctx), do: token!(ctx, "ci", ["incus.read", "runtime.read"])

  defp agent!(ctx, name, changes) do
    # Every agent has every project here.
    if changes and run(ctx, &WorkloadRoutes.current/0) == "exos",
      do: StoreFixtures.agreed!(ctx.state, ctx.uid, name),
      else: StoreFixtures.had!(ctx.state, ctx.uid, name)

    {:ok, token, _} = run(ctx, fn -> Agents.add(ctx.uid, name, changes) end)
    token
  end

  defp token!(ctx, principal, scopes) do
    {:ok, token, _} = run(ctx, fn -> BearerTokens.issue(ctx.uid, principal, scopes) end)
    token
  end

  defp switch!(ctx, route) do
    if route == "exos" do
      StoreFixtures.projects!(ctx.state, ctx.uid)

      for client <- run(ctx, &Agents.list/0),
          do: StoreFixtures.had!(ctx.state, ctx.uid, client.name)
    end

    {:ok, _} = run(ctx, fn -> WorkloadRoutes.change(ctx.uid, route) end)
    :ok
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)

  # A call that its limit ends, after exOS got a request for `path`. The limit
  # covers the whole call, so a machine that is too slow to come that far gets
  # a longer one. All attempts take 31 seconds, so a test has time for one.
  defp ended_by_limit(ctx, token, path, call \\ {"incus_instance_list", %{}}, limit \\ 1_000) do
    put_env(CallLimit, call_ms: limit)
    before = length(requests(ctx))
    {operation, input} = call
    answer = execute(token, operation, input)
    paths = ctx |> requests() |> Enum.drop(before) |> Enum.map(& &1.path)
    assert Enum.count(paths, &(&1 == "/executions")) <= 1

    cond do
      Enum.any?(paths, &String.starts_with?(&1, path)) -> answer
      limit < 16_000 -> ended_by_limit(ctx, token, path, call, limit * 2)
      true -> flunk("no request for #{path} within #{limit} ms")
    end
  end

  # Keeps the store's only write lock until `test` releases or ends.
  defp hold_store!(ctx, test) do
    caller = self()

    pid =
      spawn(fn ->
        ref = Process.monitor(test)

        run(ctx, fn ->
          Macus.Repo.transaction(fn ->
            send(caller, :held)

            receive do
              :release -> :ok
              {:DOWN, ^ref, _, _, _} -> :ok
            end
          end)
        end)
      end)

    receive do: (:held -> send(test, {:store_held, pid}))
  end

  defp release_store! do
    assert_received {:store_held, pid}
    ref = Process.monitor(pid)
    send(pid, :release)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
  end

  defp router!(ctx, handler) do
    path = Configuration.exos_socket(ctx.state)
    File.rm(path)
    start_supervised!({ExOSRouter, path: path, seed: ctx.seed, handler: handler})
  end

  defp replace_router!(ctx, handler) do
    :ok = stop_supervised(ExOSRouter)
    router!(ctx, handler)
  end

  defp with_router(ctx, handler), do: %{ctx | router: replace_router!(ctx, handler)}

  # The requests with their verified claims and bodies.
  defp requests(ctx), do: ExOSRouter.verified(ctx.router)

  defp ids(%{"results" => results}), do: ids(results)
  defp ids(results), do: Enum.map(results, & &1["operation_id"])

  defp search(token, arguments), do: tool("search", arguments, token)
  defp execute(token, operation, input), do: tool("execute", call(operation, input), token)

  # The execution of a create and its stage.
  defp stage(%{"result" => %{"governance" => governance}}),
    do: {governance["execution_id"], governance["stage"]}

  defp call("macus_" <> _ = operation, input),
    do: %{"cassette" => "macus", "operation_id" => operation, "input" => input}

  defp call(operation, input),
    do: %{"cassette" => "opsmaru_incus", "operation_id" => operation, "input" => input}

  defp tools(token) do
    %{status: 200, body: body} = rpc("tools/list", %{}, token)
    Map.new(body["result"]["tools"], &{&1["name"], &1})
  end

  defp tool(name, arguments, token) do
    params = %{"name" => name, "arguments" => arguments}
    %{status: 200, body: %{"result" => result}} = rpc("tools/call", params, token, name)
    answer = result["structuredContent"]
    failed? = is_map_key(answer, "error") or is_map_key(answer, "operation_error")
    assert result["isError"] == true == failed?
    answer
  end

  defp rpc(method, params, token, name \\ nil) do
    conn = posted(method, params, token, name)
    %{status: conn.status, body: Jason.decode!(conn.resp_body)}
  end

  defp posted(method, params, token, name) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @version,
      "io.modelcontextprotocol/clientCapabilities" => %{},
      "io.modelcontextprotocol/clientInfo" => %{"name" => "macus-test", "version" => "1.0.0"}
    }

    params = Map.put(params, "_meta", meta)
    body = %{"jsonrpc" => "2.0", "id" => "1", "method" => method, "params" => params}

    headers =
      [
        {"mcp-protocol-version", @version},
        {"mcp-method", method},
        {"content-type", "application/json"},
        {"accept", "application/json, text/event-stream"},
        {"authorization", "Bearer " <> token}
      ] ++ if(name, do: [{"mcp-name", name}], else: [])

    conn =
      for {header, value} <- headers,
          reduce: Plug.Test.conn(:post, "/mcp", Jason.encode!(body)),
          do: (conn -> Plug.Conn.put_req_header(conn, header, value))

    MacusWeb.Endpoint.call(conn, MacusWeb.Endpoint.init([]))
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:macus, key)
    Application.put_env(:macus, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:macus, key, value)
        :error -> Application.delete_env(:macus, key)
      end
    end)
  end
end
