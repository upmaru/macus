defmodule MacusWeb.ActivityRealExOSTest do
  @moduledoc """
  The activity topic of `/live` against a real exOS core, after exOS removed
  journal entries that Macus had not read. Every test has one create, which is
  submitted once by an agent on `/mcp`.

  Opt-in: `Integration/scripts/check-real-exos.sh EXOS_CHECKOUT`. What stands in
  for the rest of an appliance is in `Macus.TestSupport.ExOSCore` and
  `Macus.TestSupport.ExOSPassage`: the router and Incus are not the real ones.
  """

  # The index, the observers and the application environment are global.
  use ExUnit.Case, async: false
  import Phoenix.ChannelTest

  @moduletag :real_exos
  @moduletag capture_log: true, timeout: 900_000
  @endpoint MacusWeb.Endpoint

  alias Macus.Auth.Bearer
  alias Macus.{Configuration, Store}
  alias Macus.ExOS.{Client, Executions, Key, OwnerGrantsDelivery}
  alias Macus.Live.{Activity, Observers}
  alias Macus.MCP.CallLimit
  alias Macus.Store.WorkloadRoutes
  alias Macus.TestSupport.{AuthFixtures, DexFixtures, ExOSCore, ExOSPassage, StoreFixtures}
  alias Opsmaru.Incus.Operations.{Composite, Native}

  @version "2026-07-28"
  @topic "activity:vz-1"
  @claude "agent:claude"
  @codex "agent:codex"
  @submit ~w(executions.read executions.submit incus.read)
  @owner "macus:owner"
  @create "incus_instance_create"
  # Short lives of what Macus signs, because exOS removes no request that could
  # still be delivered.
  @timing [heartbeat: 5_000, backoff: 20, backoff_cap: 80, timeout: 3_000, lifetime: 8_000]

  setup_all do
    dir = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(dir) end)
    documents = [Composite.openapi(), Native.openapi()]
    cassette = DexFixtures.cassette!(dir, "opsmaru_incus", "0.2.0", documents)
    start_supervised!({TamaDEX.Index, path: :memory, name: Macus.Dex.Index})
    {:ok, _} = TamaDEX.import(Macus.Dex.Index, cassette.path, sha256: cassette.sha256)
    :ok
  end

  setup do
    # Short, because the path of a Unix socket is limited.
    root = "/private/tmp/mxa-" <> Base.encode16(:crypto.strong_rand_bytes(4))
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {dir, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(dir, uid)
    AuthFixtures.store!(dir, [])
    {:ok, state} = Configuration.new(dir)
    StoreFixtures.projects!(state, uid)
    {:ok, key} = Key.create(state, uid)

    names = [gateway: "macus", audience: ExOSCore.host(), target: ExOSCore.target()]
    {:ok, client} = Client.new(state, uid, [key: key, domain: "macus.internal"] ++ names)
    put_env(Macus.MCP.ExOS, client: {__MODULE__, :client, [client]})
    put_env(Macus.Live, backoff: 20, max_backoff: 80)
    put_env(CallLimit, call_ms: 8_000)
    put_env(Activity, refresh_ms: 600_000, snapshot_ms: 8_000, timing: @timing)

    exos = ExOSCore.start(root, key)
    # Core is replaced when a test restarts it.
    {:ok, holder} = Agent.start(fn -> exos end)
    on_exit(fn -> holder |> Agent.get(& &1) |> ExOSCore.stop() end)
    on_exit(&kill_observers/0)
    path = Configuration.exos_socket(state)
    passage = start_supervised!({ExOSPassage, path: path, core: ExOSCore.socket(exos)})
    others = start_supervised!({Agent, fn -> [] end}, id: :others)
    kept = start_supervised!({Agent, fn -> {[], 0} end}, id: :kept)
    ctx = %{state: state, uid: uid, client: client, holder: holder, passage: passage}
    ctx = Map.merge(ctx, %{others: others, kept: kept})

    # The owner's agreement goes to exOS as a release would send it.
    run(ctx, fn -> {:ok, _} = WorkloadRoutes.change(uid, "exos") end)
    options = [state: state, uid: uid, client: {__MODULE__, :client, [client]}]
    start_supervised!({OwnerGrantsDelivery, options ++ [interval_ms: 3_600_000]})

    # Macus asks for the reads of an agent by itself, soon after it was added.
    agents = %{claude: agent!(ctx, "claude", true), codex: agent!(ctx, "codex", false)}
    :ok = run(ctx, fn -> OwnerGrantsDelivery.settle(state, 10_000) end)
    ctx = Map.merge(ctx, agents)
    :ok = stop_supervised(OwnerGrantsDelivery)
    Process.put(:seen, [])
    ctx
  end

  def client(client), do: {:ok, client}

  # Where the cut is, as seen from the last sequence that Macus had.
  for {where, reasons} <- [
        {"beyond the cursor", ["exos_unavailable", "activity_gap"]},
        {"exactly at the cursor", ["exos_unavailable"]},
        {"before the cursor", ["exos_unavailable"]}
      ] do
    test "a cut #{where}, while disconnected", ctx do
      where = unquote(where)
      own_read!(ctx)
      join!(ctx.claude)
      assert {[], _} = complete!()

      before = if where == "before the cursor", do: ExOSCore.boundary(exos(ctx))
      # A renewal of the join adds an entry too. The next one is seconds away then,
      # so the cursor is the last entry when the connection ends.
      renewed = renewals(ctx)
      until(fn -> renewals(ctx) > renewed end)
      cursor = own_event!(ctx)
      ExOSPassage.live(ctx.passage, :down)
      at = if where == "exactly at the cursor", do: ExOSCore.boundary(exos(ctx))
      # Entries of somebody else, in every case.
      for _ <- 1..3, do: read!(ctx.codex)
      beyond = if where == "beyond the cursor", do: ExOSCore.boundary(exos(ctx))

      id = create!(ctx)
      cut!(ctx, before || at || beyond)

      case where do
        "before the cursor" -> assert before < cursor
        "exactly at the cursor" -> assert at == cursor
        "beyond the cursor" -> assert beyond > cursor
      end

      ExOSPassage.live(ctx.passage, :up)
      assert {unquote(reasons), view} = complete!()
      assert view[id] == "awaiting_approval"
      if where == "beyond the cursor", do: assert(Map.keys(view) == [id])

      succeed!(ctx, id)
      assert_followed!(ctx, id)
    end
  end

  test "a cut while joined, when Macus has read everything, is no gap", ctx do
    own_read!(ctx)
    join!(ctx.claude)
    assert {[], _} = complete!()
    own_event!(ctx)
    for _ <- 1..3, do: read!(ctx.codex)
    at = ExOSCore.boundary(exos(ctx))
    id = create!(ctx)
    until_shown!(&(&1 == id and &2 == "awaiting_approval"))
    cut!(ctx, at)

    # The join is renewed after the cut, with its old cursor.
    renewed = renewals(ctx)
    until(fn -> renewals(ctx) >= renewed + 2 end)

    succeed!(ctx, id)
    # Over the one connection, and never without a view.
    assert {[], [_]} = {interruptions(), joins(ctx)}
    assert_followed!(ctx, id)
  end

  test "a cut while joined, before Macus has read all of it, is a gap", ctx do
    own_read!(ctx)
    join!(ctx.claude)
    assert {[], _} = complete!()
    own_event!(ctx)
    ExOSPassage.live(ctx.passage, :down)
    # More than exOS reads for a channel at once.
    for _ <- 1..30, do: read!(ctx.codex)
    at = ExOSCore.boundary(exos(ctx))
    id = create!(ctx)
    ExOSCore.eligible(exos(ctx), at)

    # The channel has joined and stops after its first entries, as if core were slow.
    ExOSCore.pause_next_channel(exos(ctx))
    ExOSPassage.live(ctx.passage, :up)
    channel = ExOSCore.paused_channel(exos(ctx))
    assert ExOSCore.position(exos(ctx), channel) < at
    # The snapshot does not depend on the channel, so Macus shows it.
    assert {["exos_unavailable"], %{^id => "awaiting_approval"}} = complete!()
    cut!(ctx, at)
    ExOSCore.resume(exos(ctx), channel)

    assert {["activity_gap"], view} = complete!()
    assert view == %{id => "awaiting_approval"}
    succeed!(ctx, id)
    assert_followed!(ctx, id)
  end

  test "a cut between two pages of the snapshot", ctx do
    for _ <- 1..12, do: own_read!(ctx)
    read!(ctx.codex)
    at = ExOSCore.boundary(exos(ctx))
    for _ <- 1..25, do: own_read!(ctx)
    id = create!(ctx)
    ExOSCore.eligible(exos(ctx), at)
    before_second_page(ctx, fn -> cut!(ctx, at) end)

    join!(ctx.claude)
    assert {[], view} = complete!()
    # The first page, from before the cut, is not in it.
    assert map_size(view) == 26
    assert view[id] == "awaiting_approval"
    assert [nil, _, nil | _] = pages(ctx)

    succeed!(ctx, id)
    assert_followed!(ctx, id)
  end

  test "a change that is committed while the snapshot after a gap is read", ctx do
    {id, reasons, view} =
      recover(ctx, fn id ->
        approve!(ctx, id)
        until(fn -> ExOSCore.creates(exos(ctx)) == 1 end)
        until(fn -> "capability_accepted" in kinds(ctx, id) end)
      end)

    assert reasons == ["exos_unavailable", "activity_gap"]
    # As of the first page. What came later follows, once.
    assert view[id] == "awaiting_approval"
    until_shown!(&(&1 == id and &2 == "running"))
    :ok = ExOSCore.finish(exos(ctx))
    until_shown!(&(&1 == id and &2 == "succeeded"))
    assert_followed!(ctx, id)
  end

  test "exOS restarts while the snapshot after a gap is read", ctx do
    {id, reasons, view} =
      recover(ctx, fn id ->
        approve!(ctx, id)
        until(fn -> "capability_accepted" in kinds(ctx, id) end)
        Agent.update(ctx.holder, &ExOSCore.restart/1, 60_000)
      end)

    assert ["exos_unavailable", "activity_gap" | _] = reasons
    assert view[id] == "running"
    :ok = ExOSCore.finish(exos(ctx))
    until_shown!(&(&1 == id and &2 == "succeeded"))
    assert_followed!(ctx, id)
  end

  # Takes more than five minutes: Macus signs a create for that long, and exOS
  # keeps every request that could still be delivered.
  test "a cut that takes the create itself", ctx do
    own_read!(ctx)
    join!(ctx.claude)
    assert {[], _} = complete!()
    id = create!(ctx)
    succeed!(ctx, id)
    ExOSPassage.live(ctx.passage, :down)
    read!(ctx.codex)
    at = ExOSCore.boundary(exos(ctx))
    cut!(ctx, at, 330_000)
    refute id in for(%{metadata: %{"execution_id" => id}} <- ExOSCore.journal(exos(ctx)), do: id)

    ExOSPassage.live(ctx.passage, :up)
    assert {["exos_unavailable", "activity_gap"], view} = complete!()
    # Its end is not known here any more, and that starts nothing.
    assert view == %{}
    own_event!(ctx)
    assert_one_create!(ctx, ExOSPassage.requests(ctx.passage))

    # The agent repeats its call. exOS refuses the used dispatch.
    answer = execute(ctx.claude, @create, input("web"))
    assert "dispatch_conflict" in codes(answer)
    assert ExOSCore.creates(exos(ctx)) == 1
  end

  # A gap whose new snapshot has two pages. `fun` runs between them.
  defp recover(ctx, fun) do
    own_read!(ctx)
    join!(ctx.claude)
    assert {[], _} = complete!()
    own_event!(ctx)
    ExOSPassage.live(ctx.passage, :down)
    read!(ctx.codex)
    at = ExOSCore.boundary(exos(ctx))
    for _ <- 1..35, do: own_read!(ctx)
    id = create!(ctx)
    cut!(ctx, at)
    before_second_page(ctx, fn -> fun.(id) end)
    ExOSPassage.live(ctx.passage, :up)
    {reasons, view} = complete!()
    assert map_size(view) == 36
    {id, reasons, view}
  end

  # Runs while Macus waits for the page, before exOS has the request.
  defp before_second_page(ctx, fun) do
    second? = &(&1.principal == @claude and String.starts_with?(&1.path, "/executions?next="))
    ExOSPassage.before(ctx.passage, second?, fun)
  end

  # The continuation of each page that Macus asked for, `nil` for a first one.
  defp pages(ctx) do
    for %{method: "GET", path: "/executions" <> rest, principal: @claude} <-
          ExOSPassage.requests(ctx.passage),
        not String.starts_with?(rest, "/") do
      if rest != "", do: rest
    end
  end

  defp joins(ctx), do: Enum.filter(ExOSPassage.requests(ctx.passage), & &1.live?)

  defp renewals(ctx) do
    sql = "SELECT count(*) FROM journal_entries WHERE metadata LIKE '%JOIN%' AND principal = ?1"
    [[count]] = ExOSCore.rows(exos(ctx), sql, [@claude])
    count
  end

  defp interruptions,
    do: for({"unavailable", %{"reason" => reason}} <- Process.get(:seen), do: reason)

  defp kinds(ctx, id) do
    for %{kind: kind, metadata: %{"execution_id" => ^id}} <- ExOSCore.journal(exos(ctx)), do: kind
  end

  defp codes(%{} = map),
    do:
      for(
        {key, value} <- map,
        code <- if(key == "code", do: [value], else: codes(value)),
        do: code
      )

  defp codes(_), do: []

  ## The agents

  defp agent!(ctx, name, changes) do
    {:ok, token, _} =
      run(ctx, fn -> OwnerGrantsDelivery.add(ctx.state, ctx.uid, name, changes, []) end)

    token
  end

  defp read!(token) do
    assert %{"result" => %{}} =
             execute(token, "incus_instance_list", %{"project" => "agents"})
  end

  # A read of claude, before and after the create. Macus signs every submission of
  # an agent that may ask for changes for five minutes, and exOS keeps it that
  # long. So the test signs these, as Macus does for an agent that only looks.
  defp own_read!(ctx) do
    caller = %{principal: @claude, scopes: @submit, api_version: "1"}
    version = Process.get(:version) || version!(ctx, caller)
    dispatch = Executions.dispatch("incus_instance_list", version)
    body = Executions.body(dispatch, %{"project" => "agents"})
    Process.put(:calls, Process.get(:calls, 0) + 1)
    assert {202, %{"stage" => "succeeded"}} = signed(ctx, caller, "POST", "/executions", body)
  end

  defp version!(ctx, caller) do
    caller = %{caller | scopes: ["incus.read"]}
    {200, %{"operations" => operations}} = signed(ctx, caller, "GET", "/catalog", nil)

    [version] =
      for %{"operation_id" => "incus_instance_list"} = o <- operations, do: o["contract_version"]

    Process.put(:version, version)
    version
  end

  # Another execution of claude, shown to its end. Returns the sequence of that.
  defp own_event!(ctx) do
    own_read!(ctx)
    {sequence, _} = until_shown!(fn _, stage -> stage == "succeeded" end)
    sequence
  end

  defp input(name) do
    %{
      "project" => "agents",
      "name" => name,
      "image" => %{"alias" => "web"},
      "config" => %{"limits.cpu" => "2"},
      "start" => true,
      "idempotency_key" => "the-one-create"
    }
  end

  defp create!(ctx) do
    assert %{"result" => %{"governance" => governance}} =
             execute(ctx.claude, @create, input("web"))

    assert governance["stage"] == "awaiting_approval"
    governance["execution_id"]
  end

  # Macus cannot send a decision yet (task 2.11). The test signs the owner's.
  defp approve!(ctx, id) do
    owner = %{principal: @owner, scopes: ["approvals.decide"], api_version: "1"}
    [plan] = for {^id, plan} <- waiting(ctx), do: plan
    body = Jason.encode!(%{"step_id" => "1", "plan_sha256" => plan, "decision" => "approve"})
    assert {200, %{}} = signed(ctx, owner, "POST", "/executions/#{id}/approvals", body)
  end

  defp waiting(ctx) do
    for %{kind: "approval_requested", metadata: metadata} <- ExOSCore.journal(exos(ctx)),
        do: {metadata["execution_id"], metadata["plan_sha256"]}
  end

  defp succeed!(ctx, id) do
    approve!(ctx, id)
    until_shown!(&(&1 == id and &2 == "running"))
    until(fn -> ExOSCore.creates(exos(ctx)) == 1 end)
    :ok = ExOSCore.finish(exos(ctx))
    until_shown!(&(&1 == id and &2 == "succeeded"))
  end

  ## What the subscriber sees

  defp join!(token) do
    {:ok, bearer} = Bearer.verify(token)
    socket = socket(MacusWeb.LiveSocket, nil, %{bearer: bearer, certificate: nil})
    {:ok, reply, _} = subscribe_and_join(socket, @topic, %{})
    assert reply == %{"v" => 1, "pending" => true}
  end

  # The next push. All of them are kept in order.
  defp next!(timeout) do
    receive do
      %Phoenix.Socket.Message{topic: @topic, event: event, payload: payload} ->
        Process.put(:seen, Process.get(:seen) ++ [{event, payload}])
        {event, payload}
    after
      timeout -> flunk("nothing was pushed after #{inspect(Process.get(:seen))}")
    end
  end

  # Up to the next complete view: why there was none until then, without
  # repetitions, and the stage of each execution in it.
  defp complete!(reasons \\ []) do
    case next!(20_000) do
      {"upsert", %{"complete" => true, "executions" => executions}} ->
        {Enum.reverse(reasons), Map.new(executions, &{&1["execution_id"], &1["stage"]})}

      {"unavailable", %{"reason" => reason}} ->
        complete!(if(reason == List.first(reasons), do: reasons, else: [reason | reasons]))

      # A transition that arrived before the interruption.
      {"upsert", _} when reasons == [] ->
        complete!(reasons)
    end
  end

  defp until_shown!(match) do
    assert {"upsert", %{"executions" => [%{"execution_id" => id, "stage" => stage} = shown]}} =
             next!(20_000)

    if match.(id, stage), do: {shown["sequence"], id}, else: until_shown!(match)
  end

  ## exOS

  defp exos(ctx), do: Agent.get(ctx.holder, & &1)

  defp cut!(ctx, sequence, most \\ 30_000) do
    remember_others(ctx)
    ExOSCore.eligible(exos(ctx), sequence, most)
    events = replay(ctx, 0)
    Agent.update(ctx.kept, fn _ -> {events, sequence} end)
    ExOSCore.cut(exos(ctx), sequence)
  end

  # The executions of codex, before a cut takes them.
  defp remember_others(ctx) do
    found =
      for %{principal: @codex, metadata: %{"execution_id" => id}} <- ExOSCore.journal(exos(ctx)),
          uniq: true,
          do: id

    Agent.update(ctx.others, &Enum.uniq(&1 ++ found))
  end

  # Every test ends here. The last complete view was followed without a loss or
  # a repetition, the create was submitted once, and nobody else was shown.
  defp assert_followed!(ctx, id) do
    seen = Process.get(:seen)
    requests = ExOSPassage.requests(ctx.passage)

    {after_view, [{"upsert", view} | _]} =
      seen |> Enum.reverse() |> Enum.split_while(&(not match?({_, %{"complete" => true}}, &1)))

    shown =
      for {"upsert", %{"executions" => [execution]}} <- Enum.reverse(after_view), do: execution

    # What exOS itself replays as committed after the sequence of the view: read
    # before the cut, and again now.
    {before, cut} = Agent.get(ctx.kept, & &1)

    committed =
      for event <- Enum.uniq(before ++ replay(ctx, cut)),
          event["sequence"] > view["sequence"],
          do: event

    assert Enum.map(shown, &Map.take(&1, ["execution_id", "stage", "sequence"])) == committed
    assert List.last(committed)["execution_id"] == id

    remember_others(ctx)
    others = Agent.get(ctx.others, & &1)
    assert others != []
    ids = for {"upsert", %{"executions" => list}} <- seen, execution <- list, do: execution
    assert Enum.filter(ids, &(&1["execution_id"] in others)) == []

    assert_one_create!(ctx, requests)
  end

  defp replay(ctx, cursor) do
    reader = %{principal: @claude, scopes: ["executions.read"], api_version: "1"}

    {200, %{"events" => events, "more" => more, "after" => next}} =
      signed(ctx, reader, "GET", "/activity?after=#{cursor}", nil)

    found =
      for %{"event" => "execution", "payload" => payload} <- events,
          do: Map.take(payload, ["execution_id", "stage", "sequence"])

    if more, do: found ++ replay(ctx, next), else: found
  end

  defp assert_one_create!(ctx, requests) do
    # At exOS's door, whatever it answered.
    assert [%{principal: @claude}] =
             Enum.filter(requests, &(&1.path == "/executions" and &1.body =~ @create))

    # Every other submission is a read, which an agent asked for by itself.
    sent = for %{method: "POST", path: "/executions"} = request <- requests, do: request
    assert length(sent) == Process.get(:calls)
    assert ExOSCore.creates(exos(ctx)) == 1
  end

  defp signed(ctx, caller, method, path, body) do
    request = %{
      api: :core,
      method: method,
      path: path,
      headers: if(body, do: [{"content-type", "application/json"}], else: []),
      body: body || ""
    }

    {:ok, response} = Client.request(ctx.client, caller, request, timeout_ms: 5_000)
    {response.status, Jason.decode!(response.body)}
  end

  ## The rest

  defp execute(token, operation, input) do
    Process.put(:calls, Process.get(:calls, 0) + 1)

    arguments = %{"cassette" => "opsmaru_incus", "operation_id" => operation, "input" => input}

    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @version,
      "io.modelcontextprotocol/clientCapabilities" => %{},
      "io.modelcontextprotocol/clientInfo" => %{"name" => "macus-test", "version" => "1.0.0"}
    }

    params = %{"name" => "execute", "arguments" => arguments, "_meta" => meta}
    body = %{"jsonrpc" => "2.0", "id" => "1", "method" => "tools/call", "params" => params}

    conn =
      for {header, value} <- [
            {"mcp-protocol-version", @version},
            {"mcp-method", "tools/call"},
            {"mcp-name", "execute"},
            {"content-type", "application/json"},
            {"accept", "application/json, text/event-stream"},
            {"authorization", "Bearer " <> token}
          ],
          reduce: Plug.Test.conn(:post, "/mcp", Jason.encode!(body)),
          do: (conn -> Plug.Conn.put_req_header(conn, header, value))

    conn = MacusWeb.Endpoint.call(conn, MacusWeb.Endpoint.init([]))
    assert %{"result" => %{"structuredContent" => answer}} = Jason.decode!(conn.resp_body)
    answer
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)

  defp kill_observers do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Observers.Supervisor), is_pid(pid) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  defp until(check, left \\ 2_000) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("it did not happen")
      true -> Process.sleep(10) && until(check, left - 1)
    end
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
