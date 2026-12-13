defmodule Macus.Auth.BearerTest do
  # The state directory and owner are application environment.
  use ExUnit.Case, async: false

  alias Macus.Auth
  alias Macus.Auth.{Bearer, Token}
  alias Macus.TestSupport.{AuthFixtures, DexFixtures}

  setup do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(state, uid)
    %{state: state, uid: uid}
  end

  describe "Token" do
    test "new/3 issues a parseable token whose record holds only a verifier" do
      now = ~U[2026-11-17 10:00:00.123456Z]
      expires = DateTime.add(now, 3600)

      {:ok, token, record} =
        Token.new("owner", ["incus.read", "runtime.read"], now: now, expires_at: expires)

      assert {:ok, id, secret} = Token.parse(token)
      assert record["id"] == id
      assert record["verifier"] == Token.verifier(secret)
      refute inspect(record) =~ secret
      assert record["created_at"] == "2026-11-17T10:00:00Z"
      assert record["expires_at"] == "2026-11-17T11:00:00Z"
      assert record["revoked_at"] == nil
      assert Regex.match?(~r/\A[A-Za-z0-9\-._~+\/]+=*\z/, token)
    end

    test "new/3 refuses unknown, duplicate or empty scopes" do
      for scopes <- [
            ["incus.native"],
            ["incus.native.instances.write"],
            ["admin"],
            ["incus.read", "incus.read"],
            [],
            "incus.read"
          ] do
        assert Token.new("owner", scopes) == {:error, :invalid_scopes}, inspect(scopes)
      end
    end

    test "new/3 refuses a bad principal or a past expiry" do
      assert Token.new("", ["incus.read"]) == {:error, :invalid_principal}
      assert Token.new("a b", ["incus.read"]) == {:error, :invalid_principal}

      past = DateTime.add(DateTime.utc_now(), -1)
      assert Token.new("owner", ["incus.read"], expires_at: past) == {:error, :invalid_expiry}
      assert Token.new("owner", ["incus.read"], expires_at: "never") == {:error, :invalid_expiry}
    end

    test "parse/1 accepts only the Macus format" do
      {token, _record} = AuthFixtures.token!(["incus.read"])
      assert {:ok, _, _} = Token.parse(token)

      for bad <- [nil, "", "good-token", token <> "x", "MACUS" <> String.slice(token, 5..-1//1)] do
        assert Token.parse(bad) == :error, inspect(bad)
      end
    end

    test "verifiers and scopes match the Swift administration commands" do
      # The same vector is asserted by Tests/MacusTests/ServerAdministrationTests.swift.
      assert Token.verifier("secret") ==
               "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b"

      swift =
        File.read!(
          Path.expand("../../../../Sources/Macus/Gateway/BearerTokenStore.swift", __DIR__)
        )

      [scopes] = Regex.run(~r/static let scopes = \[(.*?)\]/s, swift, capture: :all_but_first)

      assert Regex.scan(~r/"([a-z.]+)"/, scopes, capture: :all_but_first) |> List.flatten() ==
               Token.scopes()
    end

    test "a token issued through the store verifies", %{state: state, uid: uid} do
      {:ok, config} = Macus.Configuration.new(state)
      Macus.TestSupport.StoreFixtures.start!(config, uid)

      {:ok, token, _record} =
        Macus.Store.run(config, fn ->
          Macus.Store.BearerTokens.issue(uid, "ci@host", ["incus.read", "incus.exec"])
        end)

      assert {:ok, %{principal: "ci@host", scopes: ["incus.read", "incus.exec"]}} =
               Bearer.verify(token)
    end

    test "Macus scopes are distinct; native scopes are the library's and opt-in" do
      assert Token.scopes() == Enum.uniq(Token.scopes())

      assert Enum.filter(Token.scopes(), &String.starts_with?(&1, "incus.native.")) ==
               Opsmaru.Incus.Operations.Native.scopes()

      assert {:ok, _, %{"scopes" => ["incus.read"]}} = Token.new("agent", ["incus.read"])

      assert {:ok, _, %{"scopes" => ["incus.native.read"]}} =
               Token.new("agent", ["incus.native.read"])
    end
  end

  describe "verify/1" do
    test "a stored token verifies to the owner's identity", %{state: state, uid: uid} do
      expires = DateTime.add(DateTime.utc_now(), 3600)
      {token, record} = AuthFixtures.token!(["incus.read", "incus.exec"], expires_at: expires)
      {other, other_record} = AuthFixtures.token!(["runtime.write"], principal: "ci@host")
      AuthFixtures.store!(state, [record, other_record])

      assert {:ok, verified} = Bearer.verify(token)
      assert verified.principal == "owner"
      assert verified.owner_key == Auth.owner_key(uid)
      assert verified.scopes == ["incus.read", "incus.exec"]
      assert verified.expires_at == DateTime.truncate(expires, :second)
      assert verified.claims == %{"token_id" => record["id"]}

      assert {:ok, %{principal: "ci@host", scopes: ["runtime.write"], expires_at: nil}} =
               Bearer.verify(other)
    end

    test "unknown, wrong-secret and malformed tokens are refused", %{state: state} do
      {token, record} = AuthFixtures.token!(["incus.read"])
      {unknown, _} = AuthFixtures.token!(["incus.read"])
      AuthFixtures.store!(state, [record])
      {:ok, id, _secret} = Token.parse(token)
      {:ok, _, wrong_secret} = Token.parse(unknown)

      for bad <- [unknown, "macus.#{id}.#{wrong_secret}", "good-token", nil, 42] do
        assert Bearer.verify(bad) == {:error, :invalid_token}, inspect(bad)
      end
    end

    test "revoked or expired records are refused", %{state: state} do
      {revoked, revoked_record} = AuthFixtures.token!(["incus.read"])
      {expired, expired_record} = AuthFixtures.token!(["incus.read"])

      AuthFixtures.store!(state, [
        %{revoked_record | "revoked_at" => "2026-01-01T00:00:00Z"},
        %{expired_record | "expires_at" => "2020-01-01T00:00:00Z"}
      ])

      assert Bearer.verify(revoked) == {:error, :invalid_token}
      assert Bearer.verify(expired) == {:error, :invalid_token}
    end

    test "revocation applies to the next request", %{state: state} do
      {token, record} = AuthFixtures.token!(["incus.read"])
      AuthFixtures.store!(state, [record])
      assert {:ok, _} = Bearer.verify(token)

      AuthFixtures.store!(state, [%{record | "revoked_at" => "2026-01-01T00:00:00Z"}])
      assert Bearer.verify(token) == {:error, :invalid_token}
    end

    test "records with unknown or invalid scopes never verify", %{state: state} do
      for scopes <- [
            ["incus.native"],
            ["incus.read", "incus.native.instances.write"],
            ["incus.read", "incus.read"],
            ["admin"],
            []
          ] do
        {token, record} = AuthFixtures.token!(["incus.read"])
        AuthFixtures.store!(state, [%{record | "scopes" => scopes}])
        assert Bearer.verify(token) == {:error, :invalid_token}, inspect(scopes)
      end
    end

    test "nothing verifies without a running store", %{state: state} do
      {token, record} = AuthFixtures.token!(["incus.read"])

      # No store for the state.
      assert Bearer.verify(token) == {:error, :invalid_token}

      AuthFixtures.store!(state, [record])
      assert {:ok, _} = Bearer.verify(token)

      # A stopped store, even with the record cached.
      stop_supervised!({Macus.Repo, Path.join(state, "server")})
      assert Bearer.verify(token) == {:error, :invalid_token}
    end

    test "a revocation applies to the next request despite the cache", %{state: state, uid: uid} do
      {token, record} = AuthFixtures.token!(["incus.read"])
      AuthFixtures.store!(state, [record])
      {:ok, config} = Macus.Configuration.new(state)

      assert {:ok, _} = Bearer.verify(token)
      assert {:ok, _} = Bearer.verify(token)

      assert {:ok, _, false} =
               Macus.Store.run(config, fn ->
                 Macus.Store.BearerTokens.revoke(uid, record["id"])
               end)

      assert Bearer.verify(token) == {:error, :invalid_token}
    end

    test "verification records last use at most once a minute", %{state: state} do
      {token, record} = AuthFixtures.token!(["incus.read"])
      AuthFixtures.store!(state, [record])
      {:ok, config} = Macus.Configuration.new(state)

      last_used = fn ->
        Macus.Store.run(config, fn -> Macus.Store.BearerTokens.get(record["id"]) end).last_used_at
      end

      assert last_used.() == nil
      assert {:ok, _} = Bearer.verify(token)
      assert %DateTime{} = first = last_used.()

      # Cleared behind the server's back, the next verifications within the
      # minute do not write again.
      Macus.Store.run(config, fn ->
        Macus.Repo.update_all(Macus.Store.BearerToken, set: [last_used_at: nil])
      end)

      assert {:ok, _} = Bearer.verify(token)
      assert last_used.() == nil
      assert DateTime.compare(first, DateTime.utc_now()) != :gt
    end

    test "nothing verifies without a configured owner or state", %{state: state} do
      {token, record} = AuthFixtures.token!(["incus.read"])
      AuthFixtures.store!(state, [record])

      Application.delete_env(:macus, Macus.Auth)
      assert Bearer.verify(token) == {:error, :invalid_token}

      Application.put_env(:macus, Macus.Auth, owner_uid: "501")
      assert Bearer.verify(token) == {:error, :invalid_token}

      Application.put_env(:macus, Macus.Auth, owner_uid: File.stat!(state).uid)
      Application.put_env(:macus, :state_dir, "relative/state")
      assert Bearer.verify(token) == {:error, :invalid_token}
    end
  end
end
