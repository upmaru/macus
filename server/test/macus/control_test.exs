defmodule Macus.ControlTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Macus.{Configuration, Control, Repo}
  alias Macus.Access.{Agents, Grant, Member, Members, Project, Projects, Source}
  alias Macus.Store.Event
  alias Macus.TestSupport.{DexFixtures, ProjectIncus, StoreFixtures}

  @server String.duplicate("a", 64)
  @client String.duplicate("c", 64)

  setup do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    dir = Path.join(root, "state")
    gateway = Path.join(dir, "server")
    File.mkdir_p!(gateway)
    for d <- [dir, gateway], do: File.chmod!(d, 0o700)
    {:ok, state} = Configuration.new(dir)
    uid = File.lstat!(gateway).uid
    store = StoreFixtures.start!(state, uid)
    %{state: state, uid: uid, store: store, path: Control.path(state)}
  end

  defp start_control!(store) do
    [spec] = Control.child_specs(store)
    start_supervised!(spec)
  end

  # One HTTP/1.1 exchange over the socket; {status, decoded body}.
  defp request(path, method, target, body \\ nil) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])

    payload = if body, do: Jason.encode!(body), else: ""

    headers =
      ["host: localhost", "connection: close", "content-length: #{byte_size(payload)}"] ++
        if(body, do: ["content-type: application/json"], else: [])

    send_all(
      socket,
      "#{method} #{target} HTTP/1.1\r\n" <> Enum.join(headers, "\r\n") <> "\r\n\r\n" <> payload
    )

    response = receive_all(socket, "")
    :gen_tcp.close(socket)

    case response do
      "" ->
        :closed

      response ->
        [head, body] = String.split(response, "\r\n\r\n", parts: 2)
        ["HTTP/1.1 " <> <<status::binary-size(3)>> <> _ | _] = String.split(head, "\r\n")
        {String.to_integer(status), Jason.decode!(body)}
    end
  end

  defp raw(path, bytes) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])
    send_all(socket, bytes)
    response = receive_all(socket, "")
    :gen_tcp.close(socket)
    response
  end

  # The listener can close another user's connection before the request is sent.
  # Nothing is received then, as after a request that is sent and not answered.
  defp send_all(socket, bytes) do
    case :gen_tcp.send(socket, bytes) do
      :ok -> :ok
      {:error, :closed} -> :ok
    end
  end

  defp receive_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} -> receive_all(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end

  test "the socket is the owner's alone and lists an empty store", ctx do
    start_control!(ctx.store)
    assert %File.Stat{type: :other, uid: uid, mode: mode} = File.lstat!(ctx.path)
    assert uid == ctx.uid
    assert band(mode, 0o777) == 0o600

    assert {200, %{"tokens" => []}} = request(ctx.path, "GET", "/control/tokens")
    assert {200, %{"tokens" => []}} = request(ctx.path, "GET", "/control/trust-tokens")
    assert {200, %{"engine" => nil}} = request(ctx.path, "GET", "/control/docker")
  end

  test "another user's connection is closed without a response", ctx do
    # The listener believes the owner is someone else; this test process is that "other user".
    start_control!(%{ctx.store | uid: ctx.uid + 1})
    assert request(ctx.path, "GET", "/control/tokens") == :closed
    assert raw(ctx.path, "GET /control/tokens HTTP/1.1\r\nhost: x\r\n\r\n") == ""
  end

  test "a bearer token's secret is returned only at issuance", ctx do
    start_control!(ctx.store)

    assert {201, %{"token" => "macus." <> _ = token, "record" => record}} =
             request(ctx.path, "POST", "/control/tokens", %{
               "principal" => "ci@host",
               "scopes" => ["incus.read"]
             })

    {:ok, id, secret} = Macus.Auth.Token.parse(token)
    assert record["id"] == id
    refute Map.has_key?(record, "verifier")

    {200, listing} = request(ctx.path, "GET", "/control/tokens")
    assert [%{"id" => ^id, "state" => "active"}] = listing["tokens"]
    encoded = Jason.encode!(listing)
    refute encoded =~ secret
    refute encoded =~ Macus.Auth.Token.verifier(secret)

    assert {200, %{"record" => %{"state" => "revoked"}, "already_revoked" => false}} =
             request(ctx.path, "POST", "/control/tokens/#{id}/revoke")

    assert {200, %{"already_revoked" => true}} =
             request(ctx.path, "POST", "/control/tokens/#{id}/revoke")

    assert {200, %{"events" => events}} =
             request(ctx.path, "GET", "/control/events?record=bearer_token&id=#{id}")

    owner = Macus.Auth.owner_key(ctx.uid)

    assert [
             %{"name" => "issue", "actor" => ^owner},
             %{"name" => "revoke", "actor" => ^owner, "changes" => changes}
           ] = events

    assert changes["current_state"] == %{"from" => "active", "to" => "revoked"}
    refute Jason.encode!(events) =~ secret
  end

  test "the local CLI credential is kept while current and replaced otherwise", ctx do
    start_control!(ctx.store)

    assert {201, %{"issued" => true, "token" => token, "record" => first}} =
             request(ctx.path, "POST", "/control/tokens/local", %{"current" => nil})

    assert first["principal"] == "macus-local-cli"

    assert {200, %{"issued" => false} = kept} =
             request(ctx.path, "POST", "/control/tokens/local", %{"current" => token})

    refute Map.has_key?(kept, "token")

    assert {201, %{"issued" => true, "record" => second}} =
             request(ctx.path, "POST", "/control/tokens/local", %{"current" => "garbage"})

    {200, %{"tokens" => tokens}} = request(ctx.path, "GET", "/control/tokens")

    assert Enum.map(tokens, &{&1["id"], &1["state"]}) == [
             {first["id"], "revoked"},
             {second["id"], "active"}
           ]
  end

  test "trust tokens are issued once, listed without secrets and revoked", ctx do
    start_control!(ctx.store)
    expires = DateTime.utc_now() |> DateTime.add(3_600) |> DateTime.to_iso8601()

    assert {201, %{"token" => token, "record" => record}} =
             request(ctx.path, "POST", "/control/trust-tokens", %{
               "name" => "laptop",
               "addresses" => ["127.0.0.1:8443"],
               "server_fingerprint" => @server,
               "client_fingerprint" => @client,
               "scope" => "docker",
               "expires_at" => expires
             })

    %{"secret" => secret} = token |> Base.decode64!() |> Jason.decode!()
    assert %{"scope" => "docker", "state" => "issued", "client_fingerprint" => @client} = record

    {200, listing} = request(ctx.path, "GET", "/control/trust-tokens")
    assert [%{"id" => id}] = listing["tokens"]
    refute Jason.encode!(listing) =~ secret

    assert {200, %{"record" => %{"state" => "revoked"}, "already_revoked" => false}} =
             request(ctx.path, "POST", "/control/trust-tokens/#{id}/revoke")
  end

  test "an agent client is added, completed, listed and removed", ctx do
    start_control!(ctx.store)
    clients = "/control/agent-clients"

    add = fn allow ->
      {201, %{"token" => "macus." <> _ = token, "client" => client}} =
        request(ctx.path, "POST", clients, %{"name" => "claude", "allow_changes" => allow})

      refute Jason.encode!(client) =~ token
      {token, client}
    end

    {first_token, %{"token_id" => first}} = add.(true)
    {second_token, %{"token_id" => second}} = add.(false)

    assert {200, %{"client" => %{"token_id" => ^second}, "replaced" => [replaced]}} =
             request(ctx.path, "POST", "#{clients}/claude/complete", %{"token_id" => second})

    assert %{"token_id" => ^first, "state" => "rotated", "token_state" => "revoked"} = replaced

    assert {200, %{"clients" => [listed]} = listing} = request(ctx.path, "GET", clients)

    assert %{
             "name" => "claude",
             "allow_changes" => false,
             "scopes" => ["runtime.read", "incus.read"],
             "token_state" => "active"
           } = listed

    for token <- [first_token, second_token] do
      {:ok, _id, secret} = Macus.Auth.Token.parse(token)
      refute Jason.encode!(listing) =~ secret
    end

    assert {200, %{"removed" => [%{"token_id" => ^second, "state" => "removed"}]}} =
             request(ctx.path, "POST", "#{clients}/claude/remove")

    assert {200, %{"clients" => []}} = request(ctx.path, "GET", clients)

    assert {200, %{"events" => events}} =
             request(ctx.path, "GET", "/control/events?record=agent_client&id=#{second}")

    assert Enum.map(events, & &1["name"]) == ["add", "remove"]
  end

  test "invalid requests are named errors and change nothing", ctx do
    start_control!(ctx.store)

    for {method, target, body, status, code} <- [
          {"POST", "/control/tokens",
           %{"principal" => "bad principal", "scopes" => ["incus.read"]}, 400, "invalid_request"},
          {"POST", "/control/tokens",
           %{"principal" => "macus-local-cli", "scopes" => ["incus.read"]}, 400,
           "invalid_request"},
          {"POST", "/control/tokens", %{"principal" => "ci", "scopes" => ["admin"]}, 400,
           "invalid_request"},
          {"POST", "/control/tokens/0123456789abcdef/revoke", nil, 404, "not_found"},
          {"POST", "/control/trust-tokens", %{"name" => "x"}, 400, "invalid_request"},
          {"POST", "/control/agent-clients", %{"name" => "../x", "allow_changes" => false}, 400,
           "invalid_request"},
          {"POST", "/control/agent-clients", %{"name" => "claude"}, 400, "invalid_request"},
          {"POST", "/control/agent-clients/claude/remove", nil, 404, "not_found"},
          {"GET", "/control/events?record=agent_client&id=0123456789abcdef", nil, 404,
           "not_found"},
          {"GET", "/control/events?record=widget&id=1", nil, 400, "invalid_request"},
          {"GET", "/control/events?record=agent_grant&id=1", nil, 404, "not_found"},
          {"GET", "/control/events?record=agent_grant&id=x", nil, 404, "not_found"},
          {"POST", "/control/agent-projects", %{"projects" => ["*"]}, 400, "invalid_request"},
          {"GET", "/control/nothing", nil, 404, "not_found"},
          {"GET", "/1.0", nil, 404, "not_found"}
        ] do
      assert {^status, %{"error" => %{"code" => ^code, "message" => message}}} =
               request(ctx.path, method, target, body),
             target

      assert is_binary(message)
    end

    response =
      raw(
        ctx.path,
        "POST /control/tokens HTTP/1.1\r\nhost: x\r\nconnection: close\r\ncontent-type: application/json\r\ncontent-length: 5\r\n\r\n{nope"
      )

    assert response =~ "HTTP/1.1 400"
    assert {200, %{"tokens" => []}} = request(ctx.path, "GET", "/control/tokens")
  end

  test "the list of agents says which path they use, also without an agent", ctx do
    start_control!(ctx.store)
    list = fn -> request(ctx.path, "GET", "/control/agent-clients") end

    change = fn route ->
      {:ok, _} =
        Macus.Store.run(ctx.state, fn -> Macus.Store.WorkloadRoutes.change(ctx.uid, route) end)
    end

    assert list.() ==
             {200, %{"clients" => [], "closing" => [], "workload_route" => "direct"}}

    StoreFixtures.projects!(ctx.state, ctx.uid)
    change.("exos")
    assert list.() == {200, %{"clients" => [], "closing" => [], "workload_route" => "exos"}}

    {:ok, _, _} =
      Macus.Store.run(ctx.state, fn ->
        Macus.Access.Agents.add(ctx.uid, "claude", false)
      end)

    assert {200, %{"clients" => [%{"workload_route" => "exos"}], "workload_route" => "exos"}} =
             list.()

    # The token is from before the rollback and reaches no path. The path itself is direct.
    change.("direct")

    assert {200, %{"clients" => [%{"workload_route" => "none"}], "workload_route" => "direct"}} =
             list.()

    codex = %{"name" => "codex", "allow_changes" => false}
    assert {201, _} = request(ctx.path, "POST", "/control/agent-clients", codex)

    assert {200, %{"clients" => clients, "workload_route" => "direct"}} = list.()
    assert %{"codex" => "direct"} = Map.new(clients, &{&1["name"], &1["workload_route"]})
  end

  test "the owner names the agent projects and sees what exOS has to confirm", ctx do
    start_control!(ctx.store)
    projects = "/control/agent-projects"
    clients = "/control/agent-clients"
    assert {200, %{"projects" => []}} = request(ctx.path, "GET", projects)
    named = %{"projects" => ["agents"]}

    # Agents reach every project directly, so none is called closed.
    empty = %{"made_by_macus" => [], "closed" => [], "closing" => []}

    # The runtime is off, so nobody can say whether agents can create there.
    check = %{"project" => "agents", "state" => "unknown", "problems" => [], "commands" => []}

    assert {200, empty |> Map.put("checks", [check]) |> Map.merge(named)} ==
             request(ctx.path, "POST", projects, named)

    assert {200, Map.merge(empty, %{"projects" => [], "checks" => []})} ==
             request(ctx.path, "POST", projects, %{"projects" => []})

    assert {200, _} = request(ctx.path, "POST", projects, named)

    assert {200, empty |> Map.delete("closed") |> Map.merge(named)} ==
             request(ctx.path, "GET", projects)

    assert {200, %{"grants" => []}} = request(ctx.path, "GET", "/control/agent-grants")

    Macus.Store.run(ctx.state, fn ->
      {:ok, 1} = Macus.Store.WorkloadRoutes.change(ctx.uid, "exos")
    end)

    assert {409, %{"error" => %{"message" => message}}} =
             request(ctx.path, "POST", projects, %{"projects" => ["builds"]})

    assert message ==
             "Agents use exOS already, so you can close their projects but not open another one. Nothing was changed"

    # No exOS client is configured here.
    change = %{"name" => "claude", "allow_changes" => true}

    assert {503, %{"error" => %{"code" => "exos_unavailable"}}} =
             request(ctx.path, "POST", clients, change)

    assert {200, %{"tokens" => []}} = request(ctx.path, "GET", "/control/tokens")

    StoreFixtures.agreed!(ctx.state, ctx.uid, "claude")

    {:ok, _, _} =
      Macus.Store.run(ctx.state, fn ->
        Macus.Access.Agents.add(ctx.uid, "claude", true)
      end)

    assert {200, _} = request(ctx.path, "POST", "#{clients}/claude/remove")
    assert {200, %{"grants" => grants}} = request(ctx.path, "GET", "/control/agent-grants")

    assert [
             %{
               "principal" => "agent:claude",
               "access" => "look",
               "state" => "withdrawing",
               "projects" => ["agents"]
             },
             %{"id" => id, "access" => "changes", "operations" => ["incus_instance_create"]}
           ] = grants

    assert {200, %{"events" => events}} =
             request(ctx.path, "GET", "/control/events?record=agent_grant&id=#{id}")

    assert Enum.map(events, & &1["name"]) == ["request", "activate", "withdraw"]
  end

  describe "with projects of both kinds open" do
    setup ctx do
      start_control!(ctx.store)
      {:ok, _, _} = store(ctx, fn -> Agents.add(ctx.uid, "claude", false) end)
      {200, _} = name(ctx, ["agents", "builds"])
      %{number: made!(ctx, "macus")}
    end

    for route <- ["direct", "exos"] do
      test "naming some closes none that Macus made, on the route #{route}", ctx do
        route!(ctx, unquote(route))

        assert {200, %{"projects" => ["agents", "macus"], "made_by_macus" => ["macus"]}} =
                 name(ctx, ["agents"])

        # The owner saw a list without it.
        made!(ctx, "later")
        made = ["later", "macus"]

        assert {200, %{"projects" => ["agents" | ^made], "made_by_macus" => ^made}} =
                 name(ctx, ["agents"])

        # As --none.
        assert {200, %{"projects" => ^made, "made_by_macus" => ^made}} = name(ctx, [])

        assert {200, %{"projects" => ^made, "made_by_macus" => ^made}} =
                 request(ctx.path, "GET", "/control/agent-projects")

        assert owners(ctx, "claude") == made
      end

      test "the name of one that Macus made changes nothing, on the route #{route}", ctx do
        route!(ctx, unquote(route))
        before = records(ctx)

        # Also beside a name that is not open, and together with all that are.
        for names <- [
              ["macus"],
              ["agents", "macus"],
              ["agents", "builds", "macus"],
              ["macus", "x"]
            ] do
          assert {409, %{"error" => %{"message" => message}}} = name(ctx, names)
          assert message =~ "macus mcp project close PROJECT"
          assert message =~ "Nothing was changed"
          assert records(ctx) == before
        end

        # Its name stays its own after it is closed.
        assert {200, _} = close(ctx, ctx.number, 1)
        before = records(ctx)
        assert {409, _} = name(ctx, ["agents", "macus"])
        assert records(ctx) == before
      end

      test "one is closed by its number, and no other, on the route #{route}", ctx do
        route!(ctx, unquote(route))
        made!(ctx, "later")

        assert shown(ctx, "macus") == %{
                 "number" => ctx.number,
                 "revision" => 1,
                 "name" => "macus",
                 "state" => "active",
                 "made_by_macus" => true,
                 "agents" => ["claude"]
               }

        assert {200, answer} = close(ctx, ctx.number, 1)

        # Here exOS never had anything of it.
        assert answer == %{
                 "project" => "macus",
                 "cancelled" => false,
                 "closing" => [],
                 "workload_route" => unquote(route)
               }

        assert open(ctx) == ["agents", "builds", "later"]
        assert owners(ctx, "claude") == ["later"]

        # One of the owner's own closes in the same way.
        assert %{"made_by_macus" => false, "agents" => []} = agents = shown(ctx, "agents")
        assert {200, _} = close(ctx, agents["number"], agents["revision"])
        assert open(ctx) == ["builds", "later"]
      end
    end

    test "the owner learns what agents lack in those that are named, and in no other", ctx do
      {incus, _client} = ProjectIncus.start!(ctx.state.state_dir)
      disk = %{"type" => "disk", "path" => "/", "pool" => "default"}
      profile = %{"config" => %{}, "devices" => %{"root" => disk}}

      ProjectIncus.reset!(incus, %{
        "agents" => ProjectIncus.project(%{"profile" => profile}),
        "builds" => ProjectIncus.project(),
        "macus" => ProjectIncus.project()
      })

      assert {200, %{"checks" => [check]}} = name(ctx, ["agents"])

      assert check == %{
               "project" => "agents",
               "state" => "not_ready",
               "problems" => [
                 %{"code" => "no_network", "message" => "Its profile has no network."}
               ],
               "commands" => [
                 "incus profile device add macus:default eth0 nic network=incusbr0 name=eth0 --project agents"
               ]
             }

      # Nothing is read for a command that only closes or is refused.
      read = length(ProjectIncus.log(incus))
      assert {200, %{"checks" => []}} = name(ctx, [])
      assert {409, %{"error" => _} = refused} = name(ctx, ["macus"])
      refute Map.has_key?(refused, "checks")
      assert length(ProjectIncus.log(incus)) == read
      assert ProjectIncus.writes(incus) == []
    end

    test "a number or a revision that is not the present one closes nothing", ctx do
      # Another agent came in after the owner had looked.
      {:ok, _, _} = store(ctx, fn -> Agents.add(ctx.uid, "codex", false) end)
      StoreFixtures.access!(ctx.state, ctx.uid, "codex", ["macus"])
      before = records(ctx)

      for {number, revision, status} <- [
            {ctx.number, 1, 409},
            {ctx.number, 3, 409},
            {ctx.number, nil, 400},
            {ctx.number, "2", 400},
            {"#{ctx.number}x", 2, 400},
            {"macus", 2, 400},
            {ctx.number + 1_000, 2, 404}
          ] do
        assert {^status, %{"error" => _}} = close(ctx, number, revision)
        assert records(ctx) == before
      end

      assert {200, _} = close(ctx, ctx.number, 2)
      # A second time it is closed already.
      assert {409, %{"error" => %{"message" => message}}} = close(ctx, ctx.number, 2)
      assert message =~ "changed or closed since you looked at it"
      assert {404, _} = request(ctx.path, "GET", "/control/agent-projects/macus")
    end

    test "one of the owner's that was closed and named again is another one", ctx do
      %{"number" => number, "revision" => revision} = shown(ctx, "builds")
      {200, _} = name(ctx, ["agents"])
      {200, _} = name(ctx, ["agents", "builds"])
      assert {409, _} = close(ctx, number, revision)
      assert "builds" in open(ctx)
      assert shown(ctx, "builds")["number"] != number
    end

    for route <- ["direct", "exos"], step <- [nil, "made", "covered"] do
      test "an opening with the step #{inspect(step)} is cancelled, on the route #{route}", ctx do
        route!(ctx, unquote(route))
        number = opening!(ctx, "later", unquote(step))

        # The owner sees who is to get it, before that agent has it.
        assert shown(ctx, "later") == %{
                 "number" => number,
                 "revision" => 1,
                 "name" => "later",
                 "state" => "opening",
                 "made_by_macus" => true,
                 "agents" => ["claude"]
               }

        # Naming others does not cancel it, and its name is taken already.
        assert {200, _} = name(ctx, ["agents", "builds"])
        before = records(ctx)
        assert {409, _} = name(ctx, ["later"])

        # Neither does another revision.
        for revision <- [0, 2], do: assert({409, _} = close(ctx, number, revision))
        assert records(ctx) == before

        assert close(ctx, number, 1) ==
                 {200,
                  %{
                    "project" => "later",
                    "cancelled" => true,
                    "closing" => [],
                    "workload_route" => unquote(route)
                  }}

        assert store(ctx, fn -> Enum.map(Projects.cancelled(), & &1.id) end) == [number]
        assert open(ctx) == ["agents", "builds", "macus"]
        assert owners(ctx, "claude") == ["macus"]
        assert {404, _} = request(ctx.path, "GET", "/control/agent-projects/later")
        # A lost answer, and the same again.
        assert {409, _} = close(ctx, number, 1)
      end
    end

    test "one that opens after the owner looked is closed, and not called cancelled", ctx do
      number = opening!(ctx, "later", "covered")
      assert %{"state" => "opening", "revision" => 1} = shown(ctx, "later")
      {:ok, %{revision: 1}} = store(ctx, fn -> Projects.opened(number) end)
      assert {200, %{"cancelled" => false}} = close(ctx, number, 1)
      assert store(ctx, &Projects.cancelled/0) == []

      # Another one that was cancelled says nothing about this one.
      other = opening!(ctx, "other")
      assert {200, %{"cancelled" => true}} = close(ctx, other, 1)
      assert {200, %{"cancelled" => false}} = close(ctx, ctx.number, 1)
    end
  end

  defp name(ctx, names),
    do: request(ctx.path, "POST", "/control/agent-projects", %{"projects" => names})

  defp close(ctx, number, revision) do
    path = "/control/agent-projects/#{number}/close"
    request(ctx.path, "POST", path, %{"revision" => revision})
  end

  defp shown(ctx, name) do
    {200, %{"project" => project}} =
      request(ctx.path, "GET", "/control/agent-projects/#{name}")

    project
  end

  defp made!(ctx, name) do
    number = opening!(ctx, name)
    {:ok, _} = store(ctx, fn -> StoreFixtures.opened(number) end)
    number
  end

  defp opening!(ctx, name, step \\ nil) do
    address = %Source{kind: :repository, address: "github.com/upmaru/" <> name}

    store(ctx, fn ->
      {:ok, %{id: id}} = Projects.open(ctx.uid, address, name, "agent:claude")
      if step, do: {:ok, _} = Projects.made(id)
      if step == "covered", do: {:ok, _} = Projects.covered(id)
      id
    end)
  end

  defp route!(_ctx, "direct"), do: :ok

  defp route!(ctx, route),
    do: {:ok, _} = store(ctx, fn -> Macus.Store.WorkloadRoutes.change(ctx.uid, route) end)

  defp open(ctx), do: store(ctx, &Projects.list/0)
  defp owners(ctx, name), do: store(ctx, fn -> Members.projects("agent:" <> name) end)

  # Everything that a change of the projects would touch, with its events.
  defp records(ctx) do
    store(ctx, fn ->
      for schema <- [Project, Member, Grant],
          do: {Repo.all(schema), Repo.aggregate(Event.of(schema), :count)}
    end)
  end

  defp store(ctx, fun), do: Macus.Store.run(ctx.state, fun)

  test "without a running store requests are 503", ctx do
    start_control!(ctx.store)
    stop_supervised!({Macus.Repo, Configuration.gateway_dir(ctx.state)})

    assert {503, %{"error" => %{"code" => "store_unavailable"}}} =
             request(ctx.path, "GET", "/control/tokens")
  end

  test "a leftover socket is replaced, another file refuses, and stopping removes it", ctx do
    {:ok, leftover} = :gen_tcp.listen(0, ifaddr: {:local, ctx.path})
    :gen_tcp.close(leftover)
    assert File.lstat!(ctx.path).type == :other

    assert :ok = Control.preflight(ctx.store)
    start_control!(ctx.store)
    assert {200, _} = request(ctx.path, "GET", "/control/tokens")

    stop_supervised!({Control, Configuration.gateway_dir(ctx.state)})
    refute File.exists?(ctx.path)

    File.write!(ctx.path, "")
    assert {:error, {:control_path_taken, path, 0o644}} = Control.preflight(ctx.store)
    assert path == ctx.path
    assert Control.describe({:control_path_taken, path, 0o644}) =~ "not a socket of the owner"
  end

  test "a path too long for a Unix socket refuses start" do
    long = Path.join("/private/tmp", String.duplicate("d", 100))
    {:ok, state} = Configuration.new(long)

    store = %Macus.Store{state: state, uid: 0, path: "", account: "owner"}
    assert {:error, {:control_path_too_long, _}} = Control.preflight(store)
  end
end
