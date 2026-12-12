defmodule Macus.Store.TokensTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}

  alias Macus.Store.{
    Actor,
    BearerToken,
    BearerTokens,
    Governed,
    TrustToken,
    TrustTokens
  }

  alias Macus.TestSupport.StoreFixtures

  @server String.duplicate("a", 64)
  @client String.duplicate("c", 64)

  setup do
    root = Path.join(System.tmp_dir!(), "macus-tokens-#{System.unique_integer([:positive])}")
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

  defp events(schema, parent_key, id) do
    Repo.all(
      from e in schema,
        where: field(e, ^parent_key) == ^id,
        order_by: e.id,
        preload: :actor
    )
  end

  defp trust_attrs(overrides \\ %{}) do
    Map.merge(
      %{
        "name" => "laptop",
        "addresses" => ["127.0.0.1:8443"],
        "server_fingerprint" => @server,
        "expires_at" => DateTime.utc_now() |> DateTime.add(3_600) |> DateTime.to_iso8601()
      },
      overrides
    )
  end

  describe "graphs" do
    test "the bearer token graph is exactly revoke and expire from active" do
      assert Governed.graph(BearerToken.Transitions) == [
               {"active", "expired", "expire"},
               {"active", "revoked", "revoke"}
             ]
    end

    test "the trust token graph is exactly redeem, revoke and expire from issued" do
      assert Governed.graph(TrustToken.Transitions) == [
               {"issued", "expired", "expire"},
               {"issued", "redeemed", "redeem"},
               {"issued", "revoked", "revoke"}
             ]
    end

    test "both govern current_state with the lock_version optimistic lock" do
      for schema <- [BearerToken, TrustToken] do
        assert [%{governs: :current_state, lock: :lock_version}] = schema.governors()
      end
    end
  end

  describe "bearer tokens" do
    test "issuing records an issue event by the owner and never stores the secret", context do
      run(context, fn ->
        assert {:ok, token, record} = BearerTokens.issue(context.uid, "ci", ["incus.read"])
        assert {:ok, id, secret} = Macus.Auth.Token.parse(token)
        assert record.token_id == id
        assert record.current_state == "active"

        [event] = events(BearerToken.Event, :bearer_token_id, record.id)
        assert event.name == "issue"
        assert event.actor.key == Macus.Auth.owner_key(context.uid)
        assert event.metadata.changes["current_state"] == %{"from" => nil, "to" => "active"}
        refute inspect(event) =~ secret
        refute inspect(event) =~ record.verifier
      end)
    end

    test "the local CLI principal is reserved for prepare_local", context do
      run(context, fn ->
        assert BearerTokens.issue(context.uid, "macus-local-cli", ["runtime.read"]) ==
                 {:error, :reserved_principal}
      end)
    end

    test "revoking records a revoke event by the owner from active to revoked", context do
      run(context, fn ->
        {:ok, _token, record} = BearerTokens.issue(context.uid, "ci", ["incus.read"])
        assert {:ok, revoked, false} = BearerTokens.revoke(context.uid, record.token_id)
        assert revoked.current_state == "revoked"
        assert %DateTime{} = revoked.revoked_at
        assert revoked.lock_version == record.lock_version + 1

        [_issue, event] = events(BearerToken.Event, :bearer_token_id, record.id)
        assert event.name == "revoke"
        assert event.actor.key == Macus.Auth.owner_key(context.uid)
        assert event.metadata.changes["current_state"] == %{"from" => "active", "to" => "revoked"}

        # A second revocation keeps the first and writes nothing.
        assert {:ok, again, true} = BearerTokens.revoke(context.uid, record.token_id)
        assert again.revoked_at == revoked.revoked_at
        assert length(events(BearerToken.Event, :bearer_token_id, record.id)) == 2
      end)
    end

    test "a transition not in the graph is refused and writes nothing", context do
      run(context, fn ->
        {:ok, _token, record} = BearerTokens.issue(context.uid, "ci", ["incus.read"])
        {:ok, revoked, false} = BearerTokens.revoke(context.uid, record.token_id)
        owner = Actor.owner(context.uid)

        for event <- ["activate", "revoke", "expire"] do
          assert Governed.transition(revoked, owner, event) == {:error, :invalid_transition}
        end

        assert Repo.get!(BearerToken, record.id).current_state == "revoked"
        assert length(events(BearerToken.Event, :bearer_token_id, record.id)) == 2

        # No transition leads back to active at all.
        refute Enum.any?(BearerToken.Transitions.all(), &(&1.to == "active"))
      end)
    end

    test "a stale record fails with state_changed and writes no event", context do
      run(context, fn ->
        {:ok, _token, record} = BearerTokens.issue(context.uid, "ci", ["incus.read"])
        owner = Actor.owner(context.uid)
        assert {:ok, _} = Governed.transition(record, owner, "revoke")
        # `record` still says active at lock_version 0.
        assert Governed.transition(record, owner, "expire") == {:error, :state_changed}
        assert Repo.get!(BearerToken, record.id).current_state == "revoked"
        assert length(events(BearerToken.Event, :bearer_token_id, record.id)) == 2
      end)
    end

    test "eventful checks the previous state even when the lock version matches", context do
      run(context, fn ->
        {:ok, _token, record} = BearerTokens.issue(context.uid, "ci", ["incus.read"])
        owner = Actor.owner(context.uid)
        assert {:ok, revoked} = Governed.transition(record, owner, "revoke")
        # The current lock version with a state the row no longer holds: only eventful's own
        # previous-state check (3.4) refuses it.
        stale = %{revoked | current_state: "active"}
        assert Governed.transition(stale, owner, "expire") == {:error, :state_changed}
        assert Repo.get!(BearerToken, record.id).current_state == "revoked"
        assert length(events(BearerToken.Event, :bearer_token_id, record.id)) == 2
      end)
    end

    test "concurrent revocations from the same state: one commits, one event", context do
      {:ok, _token, record} =
        run(context, fn -> BearerTokens.issue(context.uid, "ci", ["incus.read"]) end)

      repo = Store.repo(context.state)
      owner = run(context, fn -> Actor.owner(context.uid) end)
      parent = self()

      results =
        1..8
        |> Enum.map(fn _ ->
          Task.async(fn ->
            Macus.Repo.put_dynamic_repo(repo)
            send(parent, {:ready, self()})

            receive do
              :go -> Governed.transition(record, owner, "revoke")
            end
          end)
        end)
        |> tap(fn tasks ->
          for %Task{pid: pid} <- tasks, do: assert_receive({:ready, ^pid})
          for %Task{pid: pid} <- tasks, do: send(pid, :go)
        end)
        |> Task.await_many(10_000)

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert Enum.count(results, &(&1 == {:error, :state_changed})) == 7

      run(context, fn ->
        names = events(BearerToken.Event, :bearer_token_id, record.id) |> Enum.map(& &1.name)
        assert names == ["issue", "revoke"]
      end)
    end

    test "comments and parameters are bounded", context do
      run(context, fn ->
        {:ok, _token, record} = BearerTokens.issue(context.uid, "ci", ["incus.read"])
        owner = Actor.owner(context.uid)

        assert Governed.transition(record, owner, "revoke", %{},
                 comment: String.duplicate("x", 1_025)
               ) == {:error, :invalid_metadata}

        assert Governed.transition(record, owner, "revoke", %{},
                 parameters: %{"x" => String.duplicate("y", 4_096)}
               ) == {:error, :invalid_metadata}

        assert {:ok, _} =
                 Governed.transition(record, owner, "revoke", %{},
                   comment: String.duplicate("x", 1_024)
                 )
      end)
    end

    test "records are never deleted", context do
      run(context, fn ->
        {:ok, _token, _record} = BearerTokens.issue(context.uid, "ci", ["incus.read"])

        assert_raise Exqlite.Error, ~r/bearer_tokens refuses DELETE/, fn ->
          Repo.query!("DELETE FROM bearer_tokens")
        end

        assert_raise Exqlite.Error, ~r/bearer_token_events refuses UPDATE/, fn ->
          Repo.query!("UPDATE bearer_token_events SET name = 'forged'")
        end
      end)
    end

    test "prepare_local keeps a matching credential and replaces any other", context do
      run(context, fn ->
        assert {:ok, {:issued, token, first}} = BearerTokens.prepare_local(context.uid, nil)
        {:ok, id, secret} = Macus.Auth.Token.parse(token)
        current = %{"id" => id, "verifier" => Macus.Auth.Token.verifier(secret)}
        assert first.principal == "macus-local-cli"
        assert first.scopes == ["runtime.read", "runtime.write", "runtime.delete"]

        assert BearerTokens.prepare_local(context.uid, current) == {:ok, :kept}

        # A file the CLI lost or that does not match replaces the record.
        wrong = %{current | "verifier" => String.duplicate("0", 64)}
        assert {:ok, {:issued, _token, second}} = BearerTokens.prepare_local(context.uid, wrong)
        assert BearerTokens.get(first.token_id).current_state == "revoked"
        assert BearerTokens.get(second.token_id).current_state == "active"

        [_issue, revoke] = events(BearerToken.Event, :bearer_token_id, first.id)
        assert revoke.metadata.comment == "replaced by a new local CLI credential"

        locals =
          Repo.all(
            from t in BearerToken,
              where: t.principal == "macus-local-cli" and t.current_state == "active"
          )

        assert length(locals) == 1
      end)
    end
  end

  describe "trust tokens" do
    test "issuing returns a native token whose record holds only the verifier", context do
      run(context, fn ->
        assert {:ok, native, record} = TrustTokens.issue(context.uid, trust_attrs())
        assert {:ok, decoded} = Macus.Proxy.Enrollment.decode(native)
        assert decoded.client_name == "laptop"
        assert decoded.fingerprint == @server
        assert decoded.addresses == ["127.0.0.1:8443"]
        assert record.verifier == Macus.Auth.Token.verifier(decoded.secret)
        assert record.current_state == "issued"
        assert record.scope == "incus"

        [event] = events(TrustToken.Event, :trust_token_id, record.id)
        assert event.name == "issue"
        refute inspect(event) =~ decoded.secret
      end)
    end

    test "issuing refuses what the Swift command refused", context do
      now = DateTime.utc_now()

      run(context, fn ->
        for {attrs, reason} <- [
              {%{"name" => "a b"}, :invalid_name},
              {%{"addresses" => []}, :invalid_addresses},
              {%{"addresses" => ["https://host:1"]}, :invalid_addresses},
              {%{"addresses" => ["host:0"]}, :invalid_addresses},
              {%{"addresses" => ["h:1", "h:1"]}, :invalid_addresses},
              {%{"server_fingerprint" => "AA"}, :invalid_fingerprint},
              {%{"client_fingerprint" => "LAPTOP"}, :invalid_fingerprint},
              {%{"scope" => "admin"}, :invalid_scope},
              {%{"scope" => "docker"}, :unbound_docker_token},
              {%{"expires_at" => DateTime.to_iso8601(DateTime.add(now, 30))}, :invalid_expiry},
              {%{"expires_at" => DateTime.to_iso8601(DateTime.add(now, 31 * 86_400))},
               :invalid_expiry}
            ] do
          assert TrustTokens.issue(context.uid, trust_attrs(attrs)) == {:error, reason},
                 inspect(attrs)
        end

        assert TrustTokens.list() == []

        assert {:ok, _native, %TrustToken{scope: "docker", client_fingerprint: @client}} =
                 TrustTokens.issue(
                   context.uid,
                   trust_attrs(%{"scope" => "docker", "client_fingerprint" => @client})
                 )
      end)
    end

    test "redeeming consumes the token for the presenting certificate as system", context do
      run(context, fn ->
        {:ok, native, record} = TrustTokens.issue(context.uid, trust_attrs())
        {:ok, %{secret: secret}} = Macus.Proxy.Enrollment.decode(native)

        assert {:ok, redeemed} = TrustTokens.redeem(secret, @client, DateTime.utc_now())
        assert redeemed.current_state == "redeemed"
        assert redeemed.redeemed_by == @client
        assert TrustTokens.redeem(secret, @client, DateTime.utc_now()) == {:error, 403}

        [_issue, event] = events(TrustToken.Event, :trust_token_id, record.id)
        assert {event.name, event.actor.key} == {"redeem", "system:macus"}

        assert event.metadata.changes["current_state"] == %{
                 "from" => "issued",
                 "to" => "redeemed"
               }

        assert TrustTokens.revoke(context.uid, record.token_id) ==
                 {:error, {:not_issued, "redeemed"}}
      end)
    end

    test "a bound token is refused, unconsumed, for another certificate", context do
      run(context, fn ->
        {:ok, native, record} =
          TrustTokens.issue(context.uid, trust_attrs(%{"client_fingerprint" => @client}))

        {:ok, %{secret: secret}} = Macus.Proxy.Enrollment.decode(native)
        assert TrustTokens.redeem(secret, @server, DateTime.utc_now()) == {:error, 403}
        assert TrustTokens.get(record.token_id).current_state == "issued"
        assert {:ok, _} = TrustTokens.redeem(secret, @client, DateTime.utc_now())
      end)
    end

    test "revoking records a revoke event by the owner", context do
      run(context, fn ->
        {:ok, native, record} = TrustTokens.issue(context.uid, trust_attrs())
        {:ok, %{secret: secret}} = Macus.Proxy.Enrollment.decode(native)
        assert {:ok, revoked, false} = TrustTokens.revoke(context.uid, record.token_id)
        assert revoked.current_state == "revoked"
        assert {:ok, _, true} = TrustTokens.revoke(context.uid, record.token_id)
        assert TrustTokens.redeem(secret, @client, DateTime.utc_now()) == {:error, 403}

        [_issue, event] = events(TrustToken.Event, :trust_token_id, record.id)
        assert {event.name, event.actor.key} == {"revoke", Macus.Auth.owner_key(context.uid)}
      end)
    end

    test "concurrent redemptions from the same state: one commits, one event", context do
      {:ok, native, record} =
        run(context, fn -> TrustTokens.issue(context.uid, trust_attrs()) end)

      {:ok, %{secret: secret}} = Macus.Proxy.Enrollment.decode(native)
      repo = Store.repo(context.state)

      results =
        1..8
        |> Enum.map(fn _ ->
          Task.async(fn ->
            Macus.Repo.put_dynamic_repo(repo)
            TrustTokens.redeem(secret, @client, DateTime.utc_now())
          end)
        end)
        |> Task.await_many(10_000)

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert Enum.count(results, &(&1 == {:error, 403})) == 7

      run(context, fn ->
        assert events(TrustToken.Event, :trust_token_id, record.id) |> Enum.map(& &1.name) ==
                 ["issue", "redeem"]
      end)
    end
  end
end
