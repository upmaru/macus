defmodule Macus.Store.AgentClientsTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}

  alias Macus.Store.{
    AgentClient,
    AgentClients,
    BearerToken,
    BearerTokens,
    Governed
  }

  alias Macus.TestSupport.StoreFixtures

  @look_only ["runtime.read", "incus.read"]
  @changes ["runtime.read", "incus.read", "incus.write", "incus.exec"]

  setup do
    root = Path.join(System.tmp_dir!(), "macus-clients-#{System.unique_integer([:positive])}")
    gateway = Path.join([root, "state", "server"])
    File.mkdir_p!(gateway)
    for dir <- [root, Path.dirname(gateway), gateway], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(Path.dirname(gateway))
    uid = File.lstat!(gateway).uid
    StoreFixtures.start!(state, uid)
    %{state: state, uid: uid}
  end

  defp run(context, fun), do: Store.run(context.state, fun)

  # The issued client, by the ID of its token.
  defp add!(context, name, allow_changes, opts \\ []) do
    {:ok, _token, client} = AgentClients.add(context.uid, name, allow_changes, opts)
    client.bearer_token.token_id
  end

  defp token_state(id), do: BearerTokens.get(id).current_state

  defp client(token_id) do
    Repo.one!(
      from c in AgentClient,
        join: t in assoc(c, :bearer_token),
        where: t.token_id == ^token_id
    )
  end

  defp events(token_id) do
    id = client(token_id).id

    Repo.all(
      from e in AgentClient.Event,
        where: e.agent_client_id == ^id,
        order_by: e.id,
        preload: :actor
    )
  end

  # Every token that still works has an active client record naming it.
  defp assert_revocable do
    valid =
      Repo.all(
        from t in BearerToken,
          where: t.current_state == "active" and like(t.principal, "agent:%"),
          select: t.token_id
      )

    recorded = Enum.map(AgentClients.list(), & &1.bearer_token.token_id)
    assert valid -- recorded == []
  end

  test "the graph is exactly rotate and remove from active" do
    assert Governed.graph(AgentClient.Transitions) == [
             {"active", "removed", "remove"},
             {"active", "rotated", "rotate"}
           ]

    assert [%{governs: :current_state, lock: :lock_version}] = AgentClient.governors()
  end

  test "neither access has a scope that deletes, changes the runtime or is native" do
    assert AgentClients.scopes(false) == @look_only
    assert AgentClients.scopes(true) == @changes
  end

  test "adding issues a token for agent:NAME, 90 days, with one event and no secret", context do
    run(context, fn ->
      now = ~U[2026-12-26 10:00:00Z]
      assert {:ok, token, client} = AgentClients.add(context.uid, "claude", false, now: now)
      assert {:ok, id, secret} = Macus.Auth.Token.parse(token)

      record = BearerTokens.get(id)
      assert record.principal == "agent:claude"
      assert record.scopes == @look_only
      assert DateTime.diff(record.expires_at, now, :day) == 90

      assert [event] = events(id)
      assert event.name == "add"
      assert event.actor.key == Macus.Auth.owner_key(context.uid)
      assert event.metadata.changes["current_state"] == %{"from" => nil, "to" => "active"}

      assert event.metadata.parameters == %{
               "name" => "claude",
               "allow_changes" => false,
               "token_id" => id
             }

      for value <- [client, client(id), event, AgentClients.to_map(client)] do
        refute inspect(value, limit: :infinity) =~ secret
      end

      map = AgentClients.to_map(client)
      assert %{"name" => "claude", "state" => "active", "token_id" => ^id} = map
      assert map["allow_changes"] == false and map["scopes"] == @look_only
      refute inspect(map) =~ record.verifier
    end)
  end

  test "a new token's access is what was asked for, whatever the client had", context do
    run(context, fn ->
      for {allow, scopes} <- [{true, @changes}, {false, @look_only}, {true, @changes}] do
        id = add!(context, "claude", allow)
        assert {:ok, current, _} = AgentClients.complete(context.uid, "claude", id)
        assert current.allow_changes == allow
        assert BearerTokens.get(id).scopes == scopes
        assert [%{allow_changes: ^allow}] = AgentClients.list()
      end
    end)
  end

  test "the old token works until the new one is completed", context do
    run(context, fn ->
      old = add!(context, "claude", true)
      other = add!(context, "codex", false)
      assert {:ok, _, []} = AgentClients.complete(context.uid, "claude", old)

      new = add!(context, "claude", false)
      assert {token_state(old), token_state(new)} == {"active", "active"}
      assert length(AgentClients.list()) == 3
      assert_revocable()

      assert {:ok, _, [replaced]} = AgentClients.complete(context.uid, "claude", new)
      assert replaced.bearer_token.token_id == old
      assert {token_state(old), token_state(new)} == {"revoked", "active"}
      assert client(old).current_state == "rotated"
      # The other client is untouched.
      assert token_state(other) == "active"

      assert [%{name: "add"}, rotate] = events(old)
      assert rotate.name == "rotate"
      assert rotate.actor.key == Macus.Auth.owner_key(context.uid)
      assert rotate.metadata.changes["current_state"] == %{"from" => "active", "to" => "rotated"}
      assert [%{name: "add"}] = events(new)

      # Completing again changes nothing.
      assert {:ok, _, []} = AgentClients.complete(context.uid, "claude", new)
      assert length(events(old)) == 2
      assert length(events(new)) == 1
    end)
  end

  test "an unfinished replacement is ended by the next add or remove", context do
    run(context, fn ->
      # The command stopped after each of these, before it completed one.
      lost = for _ <- 1..3, do: add!(context, "claude", true)
      assert_revocable()

      kept = add!(context, "claude", false)
      assert {:ok, _, replaced} = AgentClients.complete(context.uid, "claude", kept)
      assert Enum.map(replaced, & &1.bearer_token.token_id) == lost
      assert Enum.all?(lost, &(token_state(&1) == "revoked"))

      again = add!(context, "claude", true)
      assert {:ok, removed} = AgentClients.remove(context.uid, "claude")
      assert Enum.map(removed, & &1.bearer_token.token_id) == [kept, again]
      assert {token_state(kept), token_state(again)} == {"revoked", "revoked"}
      assert AgentClients.list() == []
    end)
  end

  test "only the client's own valid token can be completed", context do
    run(context, fn ->
      claude = add!(context, "claude", false)
      codex = add!(context, "codex", false)
      dead = add!(context, "claude", false)
      {:ok, _, false} = BearerTokens.revoke(context.uid, dead)
      {:ok, _, free} = BearerTokens.issue(context.uid, "ci", ["incus.read"])

      for id <- [codex, dead, free.token_id, "0123456789abcdef", nil, 1] do
        assert AgentClients.complete(context.uid, "claude", id) == {:error, :not_found}
      end

      assert token_state(claude) == "active"
      assert client(claude).current_state == "active"
    end)
  end

  test "a token that expired before it was completed replaces nothing", context do
    run(context, fn ->
      now = DateTime.utc_now()
      old = add!(context, "claude", true)
      new = add!(context, "claude", false, now: now, expires_at: DateTime.add(now, 60))

      # The expiry job has not run, so the record still says active.
      assert token_state(new) == "active"

      assert {:error, :token_expired} =
               AgentClients.complete(context.uid, "claude", new, now: DateTime.add(now, 60))

      assert token_state(old) == "active"
      assert client(old).current_state == "active"

      assert {:ok, _, [_]} =
               AgentClients.complete(context.uid, "claude", new, now: DateTime.add(now, 59))

      assert token_state(old) == "revoked"
    end)
  end

  test "removing revokes the token with one event each", context do
    run(context, fn ->
      id = add!(context, "codex", true)
      assert {:ok, [removed]} = AgentClients.remove(context.uid, "codex")
      assert removed.current_state == "removed"
      assert token_state(id) == "revoked"
      assert Enum.map(events(id), & &1.name) == ["add", "remove"]
      assert AgentClients.remove(context.uid, "codex") == {:error, :not_found}

      # Only the named token, when its file could not be written.
      kept = add!(context, "claude", false)
      unwritten = add!(context, "claude", false)
      assert {:ok, [_]} = AgentClients.remove(context.uid, "claude", unwritten)
      assert {token_state(kept), token_state(unwritten)} == {"active", "revoked"}
      assert AgentClients.remove(context.uid, "claude", unwritten) == {:error, :not_found}
    end)
  end

  test "a client whose token expired or was revoked by ID can be replaced and removed", context do
    run(context, fn ->
      now = DateTime.utc_now()
      expired = add!(context, "claude", false, expires_at: DateTime.add(now, 60))
      assert BearerTokens.expire_due(DateTime.add(now, 61)) == 1
      revoked = add!(context, "codex", false)
      {:ok, _, false} = BearerTokens.revoke(context.uid, revoked)

      states = Enum.map(AgentClients.list(), &AgentClients.to_map(&1)["token_state"])
      assert states == ["expired", "revoked"]

      new = add!(context, "claude", false)
      assert {:ok, _, [_]} = AgentClients.complete(context.uid, "claude", new)
      assert token_state(expired) == "expired"
      assert {:ok, [_]} = AgentClients.remove(context.uid, "codex")
    end)
  end

  test "invalid requests write nothing", context do
    run(context, fn ->
      for name <-
            ["", "Claude", "../x", "a.b", "-a", "a b", "agent:a", nil, 1] ++
              [String.duplicate("a", 64), "claude\n"] do
        assert AgentClients.add(context.uid, name, false) == {:error, :invalid_client_name}
        assert AgentClients.remove(context.uid, name) == {:error, :invalid_client_name}
      end

      for access <- [nil, "true", ["incus.delete"]] do
        assert AgentClients.add(context.uid, "claude", access) == {:error, :invalid_access}
      end

      past = DateTime.add(DateTime.utc_now(), -1)

      assert AgentClients.add(context.uid, "claude", false, expires_at: past) ==
               {:error, :invalid_expiry}

      # An agent's principal always comes with a client record.
      assert BearerTokens.issue(context.uid, "agent:claude", ["incus.read"]) ==
               {:error, :invalid_principal}

      assert BearerTokens.list() == []
      assert Repo.aggregate(AgentClient.Event, :count) == 0
    end)
  end

  test "a failure while completing or removing changes nothing", context do
    run(context, fn ->
      old = add!(context, "claude", false)
      new = add!(context, "claude", false)

      # The last write of each: the token's event.
      Repo.query!("""
      CREATE TRIGGER fail BEFORE INSERT ON bearer_token_events
      BEGIN SELECT RAISE(ABORT, 'full'); END
      """)

      for change <- [
            fn -> AgentClients.complete(context.uid, "claude", new) end,
            fn -> AgentClients.remove(context.uid, "claude") end,
            # Neither a token without a record nor a record without a token.
            fn -> AgentClients.add(context.uid, "codex", false) end
          ] do
        assert_raise Exqlite.Error, fn -> change.() end
      end

      assert Enum.map([old, new], &token_state/1) == ["active", "active"]
      assert Enum.map([old, new], &client(&1).current_state) == ["active", "active"]
      assert length(events(old)) == 1
      assert length(BearerTokens.list()) == 2
      assert_revocable()
    end)
  end

  test "records and events are never deleted or changed", context do
    run(context, fn ->
      add!(context, "claude", false)

      assert_raise Exqlite.Error, ~r/agent_clients refuses DELETE/, fn ->
        Repo.query!("DELETE FROM agent_clients")
      end

      for sql <- ["DELETE FROM agent_client_events", "UPDATE agent_client_events SET name = 'x'"] do
        assert_raise Exqlite.Error, ~r/agent_client_events refuses/, fn -> Repo.query!(sql) end
      end
    end)
  end
end
