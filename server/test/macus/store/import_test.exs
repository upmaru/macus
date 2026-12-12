defmodule Macus.Store.ImportTest do
  # Bearer verification reads the state and owner from application environment.
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Auth.{Bearer, Token}
  alias Macus.Store.{BearerToken, Boot, DockerEngine, Import, TrustToken}
  alias Macus.TestSupport.{AuthFixtures, DexFixtures, StoreFixtures}

  @now ~U[2026-12-11 10:00:00Z]

  setup do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state, uid} = AuthFixtures.state!(root)
    {:ok, config} = Configuration.new(state)
    %{state: state, config: config, uid: uid, gateway: Configuration.gateway_dir(config)}
  end

  defp write!(ctx, name, document, mode \\ 0o600) do
    path = Path.join(ctx.gateway, name)
    File.write!(path, if(is_binary(document), do: document, else: Jason.encode!(document)))
    File.chmod!(path, mode)
    path
  end

  defp token!(principal, scopes, opts) do
    {:ok, token, record} = Token.new(principal, scopes, Keyword.put_new(opts, :now, @now))
    {token, record}
  end

  defp trust_record(name, opts) do
    secret = "secret-#{name}"

    record =
      %{
        "id" => Keyword.fetch!(opts, :id),
        "verifier" => Token.verifier(secret),
        "name" => name,
        "created_at" => "2026-12-01T10:00:00Z",
        "expires_at" => Keyword.get(opts, :expires_at, "2036-01-01T10:00:00Z"),
        "revoked_at" => Keyword.get(opts, :revoked_at)
      }

    case Keyword.get(opts, :bound) do
      nil ->
        record

      fingerprint ->
        Map.merge(record, %{"client_fingerprint" => fingerprint, "scopes" => ["docker"]})
    end
  end

  # Starts the repo alone, so the test runs the boot steps itself.
  defp repo!(ctx) do
    {:ok, store} = Store.prepare(ctx.config, ctx.uid, account: "owner")
    start_supervised!(Store.repo_spec(store))
    store
  end

  defp all(ctx, query), do: Store.run(ctx.config, fn -> Repo.all(query) end)

  defp import_events(ctx, event) do
    all(ctx, from(e in event, order_by: e.id, preload: :actor))
  end

  defp listing(ctx), do: ctx.gateway |> File.ls!() |> Enum.sort()

  test "the first start imports every store in one go and renames the files", ctx do
    # Verified against the real clock below, so it expires far from any test run.
    {active, active_record} =
      token!("owner", ["incus.read"], expires_at: ~U[2036-12-11 10:00:00Z])

    {revoked, revoked_record} = token!("ci", ["runtime.read"], [])
    {expired, expired_record} = token!("old", ["incus.read"], expires_at: DateTime.add(@now, 60))

    revoked_record = %{revoked_record | "revoked_at" => "2026-12-05T10:00:00Z"}
    expired_record = %{expired_record | "expires_at" => "2026-12-02T10:00:00Z"}

    write!(ctx, "bearer-tokens.json", %{
      "schema_version" => 1,
      "tokens" => [active_record, revoked_record, expired_record]
    })

    fingerprint = String.duplicate("ab", 32)
    redeemer = String.duplicate("cd", 32)

    write!(ctx, "trust-tokens.json", %{
      "schema_version" => 1,
      "tokens" => [
        trust_record("laptop", id: "1111111111111111"),
        trust_record("phone", id: "2222222222222222"),
        trust_record("tablet", id: "3333333333333333", revoked_at: "2026-12-03T10:00:00Z"),
        trust_record("docker", id: "4444444444444444", bound: fingerprint)
      ]
    })

    write!(ctx, "trust-token-redemptions.json", %{
      "schema_version" => 1,
      "redemptions" => [
        %{
          "id" => "2222222222222222",
          "redeemed_at" => "2026-12-02T10:00:00Z",
          "fingerprint" => redeemer
        }
      ]
    })

    write!(ctx, "docker.json", %{
      "schema_version" => 1,
      "enabled" => true,
      "project" => "default",
      "instance" => "macus-docker"
    })

    StoreFixtures.start!(ctx.config, ctx.uid)
    AuthFixtures.configure!(ctx.state, ctx.uid)
    Bearer.invalidate()

    # All three verify or are refused exactly as before.
    assert {:ok, %{principal: "owner"}} = Bearer.verify(active)
    assert {:error, _} = Bearer.verify(revoked)
    assert {:error, _} = Bearer.verify(expired)

    assert Enum.map(
             all(ctx, from(t in BearerToken, order_by: t.principal)),
             &{&1.principal, &1.current_state}
           ) ==
             [{"ci", "revoked"}, {"old", "active"}, {"owner", "active"}]

    assert Enum.map(all(ctx, from(t in TrustToken, order_by: t.token_id)), fn t ->
             {t.name, t.scope, t.current_state, t.redeemed_by, t.client_fingerprint}
           end) == [
             {"laptop", "incus", "issued", nil, nil},
             {"phone", "incus", "redeemed", redeemer, nil},
             {"tablet", "incus", "revoked", nil, nil},
             {"docker", "docker", "issued", nil, fingerprint}
           ]

    assert [%DockerEngine{current_state: "ready", enabled: true, instance: "macus-docker"}] =
             all(ctx, DockerEngine)

    # One creation event `import` per record, by system:macus.
    for {event, count} <- [{BearerToken.Event, 3}, {TrustToken.Event, 4}, {DockerEngine.Event, 1}] do
      events = import_events(ctx, event)
      assert length(events) == count
      assert Enum.all?(events, &(&1.name == "import" and &1.actor.key == "system:macus"))
    end

    # The files are kept, renamed, and the secret was never stored.
    assert listing(ctx) -- ["macus.db", "macus.db-shm", "macus.db-wal"] == [
             "bearer-tokens.json.imported",
             "docker.json.imported",
             "trust-token-redemptions.json.imported",
             "trust-tokens.json.imported"
           ]

    refute File.read!(Store.path(ctx.config)) =~ active
  end

  test "a disabled engine is imported as stopped", ctx do
    write!(ctx, "docker.json", %{
      "schema_version" => 1,
      "enabled" => false,
      "project" => "default",
      "instance" => "macus-docker"
    })

    StoreFixtures.start!(ctx.config, ctx.uid)
    assert [%DockerEngine{current_state: "stopped", enabled: false}] = all(ctx, DockerEngine)
  end

  test "a malformed file leaves every file in place, stores nothing and stops the start", ctx do
    {_token, record} = token!("owner", ["incus.read"], [])
    bearer = write!(ctx, "bearer-tokens.json", %{"schema_version" => 1, "tokens" => [record]})
    docker = write!(ctx, "docker.json", "{\"schema_version\": 1, \"enabled\": ")
    before = listing(ctx)
    store = repo!(ctx)

    assert {:error, {:import_malformed, ^docker, _reason} = reason} = Boot.run(store, now: @now)
    assert Boot.describe(reason) =~ "docker.json cannot be imported"
    assert Boot.describe(reason) =~ "every file was left in place"

    assert all(ctx, BearerToken) == []
    assert Store.run(ctx.config, fn -> Repo.query!("SELECT * FROM store_info").rows end) == []
    assert listing(ctx) -- ["macus.db", "macus.db-shm", "macus.db-wal"] == before -- ["macus.db"]
    assert File.exists?(bearer)

    # The supervised boot refuses the same way.
    assert {:error, _} = start_supervised(hd(Boot.child_specs(store)))
  end

  test "unsafe or invalid files are refused with the reason", ctx do
    {_token, record} = token!("owner", ["incus.read"], [])

    cases = [
      {"bearer-tokens.json", Jason.encode!(%{"schema_version" => 1, "tokens" => [record]}), 0o644,
       "gives group or other access"},
      {"bearer-tokens.json", Jason.encode!(%{"schema_version" => 2, "tokens" => []}), 0o600,
       "not a schema 1 document"},
      {"bearer-tokens.json",
       Jason.encode!(%{"schema_version" => 1, "tokens" => [%{record | "verifier" => "x"}]}),
       0o600, "a record is malformed"},
      {"bearer-tokens.json",
       Jason.encode!(%{"schema_version" => 1, "tokens" => [record, record]}), 0o600,
       "a record ID repeats"},
      {"trust-tokens.json",
       Jason.encode!(%{
         "schema_version" => 1,
         "tokens" => [Map.put(trust_record("x", id: "1111111111111111"), "scopes", ["docker"])]
       }), 0o600, "a record is malformed"},
      {"trust-token-redemptions.json",
       Jason.encode!(%{"schema_version" => 1, "redemptions" => [%{"id" => "1"}]}), 0o600,
       "a record is malformed"}
    ]

    store = repo!(ctx)
    {:ok, _migrated} = Store.run(ctx.config, fn -> Store.Migrator.migrate(store, @now) end)

    for {name, bytes, mode, message} <- cases do
      path = write!(ctx, name, bytes, mode)

      assert {:error, {:import_malformed, ^path, reason}} =
               Store.run(ctx.config, fn -> Import.run(ctx.config, ctx.uid, @now) end)

      assert reason =~ message
      File.rm!(path)
    end

    link = Path.join(ctx.gateway, "docker.json")
    File.ln_s!("/etc/hosts", link)

    assert {:error, {:import_malformed, ^link, "not a regular file (symlink)"}} =
             Boot.run(store, now: @now)
  end

  test "an existing .imported file is never replaced", ctx do
    {_token, record} = token!("owner", ["incus.read"], [])
    path = write!(ctx, "bearer-tokens.json", %{"schema_version" => 1, "tokens" => [record]})
    write!(ctx, "bearer-tokens.json.imported", "earlier")
    store = repo!(ctx)

    assert {:error, {:import_malformed, ^path, "bearer-tokens.json.imported already exists"}} =
             Boot.run(store, now: @now)

    assert File.read!(path <> ".imported") == "earlier"
    assert all(ctx, BearerToken) == []
  end

  test "once imported, a start that finds a store file again refuses", ctx do
    {_token, record} = token!("owner", ["incus.read"], [])
    write!(ctx, "bearer-tokens.json", %{"schema_version" => 1, "tokens" => [record]})
    store = repo!(ctx)

    assert :ok = Boot.run(store, now: @now)
    assert :ok = Boot.run(store, now: @now)
    assert [%BearerToken{}] = all(ctx, BearerToken)

    # Renaming the file back makes two sources that could diverge.
    File.rename!(
      Path.join(ctx.gateway, "bearer-tokens.json.imported"),
      Path.join(ctx.gateway, "bearer-tokens.json")
    )

    path = Path.join(ctx.gateway, "bearer-tokens.json")
    assert {:error, {:import_unimported, ^path} = reason} = Boot.run(store, now: @now)
    assert Boot.describe(reason) =~ "move it aside"
    assert [%BearerToken{}] = all(ctx, BearerToken)
  end

  test "a state without JSON stores records the import and nothing else", ctx do
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)

    assert all(ctx, BearerToken) == [] and all(ctx, TrustToken) == [] and
             all(ctx, DockerEngine) == []

    assert [["imported", _at]] =
             Store.run(ctx.config, fn -> Repo.query!("SELECT key, value FROM store_info").rows end)
  end
end
