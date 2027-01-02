defmodule Macus.Store.ImportTest do
  # Bearer verification reads the state and owner from application environment.
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Auth.{Bearer, Token}
  alias Macus.Store.{BearerToken, Boot, DockerEngine, Event, Import, TrustToken}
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

  defp import_events(ctx, schema) do
    all(ctx, from(e in Event.of(schema), order_by: e.id, preload: :actor))
  end

  defp listing(ctx), do: ctx.gateway |> File.ls!() |> Enum.sort()

  defp facts(ctx) do
    ctx.config
    |> Store.run(fn -> Repo.query!("SELECT key, value FROM store_info").rows end)
    |> Map.new(fn [key, value] -> {key, value} end)
  end

  defp receipt!(ctx) do
    case Map.fetch(facts(ctx), "import_receipt") do
      {:ok, value} -> Jason.decode!(value)
      :error -> flunk("no import receipt")
    end
  end

  defp sha256!(path), do: :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)

  # The four legacy stores, each with one record worth importing.
  defp write_stores!(ctx) do
    {_token, bearer} = token!("owner", ["incus.read"], expires_at: ~U[2036-12-11 10:00:00Z])

    write!(ctx, "bearer-tokens.json", %{"schema_version" => 1, "tokens" => [bearer]})

    write!(ctx, "trust-tokens.json", %{
      "schema_version" => 1,
      "tokens" => [
        trust_record("laptop", id: "1111111111111111"),
        trust_record("phone", id: "2222222222222222")
      ]
    })

    write!(ctx, "trust-token-redemptions.json", %{
      "schema_version" => 1,
      "redemptions" => [
        %{
          "id" => "2222222222222222",
          "redeemed_at" => "2026-12-02T10:00:00Z",
          "fingerprint" => String.duplicate("cd", 32)
        }
      ]
    })

    write!(ctx, "docker.json", %{
      "schema_version" => 1,
      "enabled" => true,
      "project" => "default",
      "instance" => "macus-docker"
    })
  end

  # Puts a completed import back to the state a crash between the commit
  # and the last move leaves: the receipt pending again, the named files at
  # their original names. An empty list replays a crash after the last move
  # but before the receipt was marked complete.
  defp rewind!(ctx, names) do
    for name <- names do
      File.rename!(Path.join(ctx.gateway, name <> ".imported"), Path.join(ctx.gateway, name))
    end

    pending =
      receipt!(ctx)
      |> Map.put("completed_at", nil)
      |> Jason.encode!()

    Store.run(ctx.config, fn ->
      Repo.query!("UPDATE store_info SET value = ? WHERE key = 'import_receipt'", [pending])
    end)
  end

  defp snapshot(ctx) do
    {
      all(ctx, from(t in BearerToken, order_by: t.token_id)) |> Enum.map(& &1.token_id),
      all(ctx, from(t in TrustToken, order_by: t.token_id)) |> Enum.map(& &1.token_id),
      length(all(ctx, from(e in DockerEngine))),
      length(all(ctx, from(e in Event.of(BearerToken)))),
      length(all(ctx, from(e in Event.of(TrustToken)))),
      length(all(ctx, from(e in Event.of(DockerEngine))))
    }
  end

  defp renamed_listing, do: Enum.map(Import.files(), &(&1 <> ".imported")) |> Enum.sort()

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
    for {schema, count} <- [{BearerToken, 3}, {TrustToken, 4}, {DockerEngine, 1}] do
      events = import_events(ctx, schema)
      assert length(events) == count
      assert Enum.all?(events, &(&1.name == "import" and &1.actor.key == "system:macus"))
    end

    # The files are kept, renamed, and the secret was never stored.
    assert listing(ctx) -- ["macus.db", "macus.db-shm", "macus.db-wal"] ==
             [
               "bearer-tokens.json.imported",
               "docker.json.imported",
               "trust-token-redemptions.json.imported",
               "trust-tokens.json.imported"
             ]

    # The receipt names every imported file, in the import's order, with
    # the digest of its bytes, and is complete after the renames.
    receipt = receipt!(ctx)
    assert receipt["completed_at"] =~ ~r/\A\d{4}-\d{2}-\d{2}T/
    assert Enum.map(receipt["entries"], & &1["file"]) == Import.files()

    for entry <- receipt["entries"] do
      assert entry["sha256"] ==
               sha256!(Path.join(ctx.gateway, entry["file"] <> ".imported"))
    end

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

    rows =
      Store.run(ctx.config, fn -> Repo.query!("SELECT key, value FROM store_info").rows end)

    assert rows |> Enum.map(&hd/1) |> Enum.sort() == ["import_receipt", "imported"]
    assert [["imported", at]] = Enum.filter(rows, fn [key, _] -> key == "imported" end)
    assert at =~ ~r/\A\d{4}-\d{2}-\d{2}T/

    # Even the empty import carries the marker and a receipt of its files.
    receipt = receipt!(ctx)
    assert receipt["entries"] == []
    assert receipt["completed_at"] =~ ~r/\A\d{4}-\d{2}-\d{2}T/
  end

  test "a crash before the first move resumes every move and leaves the records and events",
       ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)

    # A crash between the commit and the first move: every file back at its
    # original name, the receipt pending.
    rewind!(ctx, Import.files())

    assert :ok = Boot.run(store, now: @now)

    assert listing(ctx) -- ["macus.db", "macus.db-shm", "macus.db-wal"] == renamed_listing()
    assert receipt!(ctx)["completed_at"] =~ ~r/\A\d{4}-\d{2}-\d{2}T/
    assert snapshot(ctx) == before

    # A second start finds the cleanup complete and changes nothing.
    assert :ok = Boot.run(store, now: @now)
    assert snapshot(ctx) == before
  end

  test "resumption finishes only the moves a crash left", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)
    files = Import.files()

    # A crash after each prefix of the ordered moves: the moved prefix stays
    # renamed while the rest replay from their original names, and the
    # records and events never change.
    for moved_count <- 1..(length(files) - 1) do
      rewind!(ctx, Enum.drop(files, moved_count))

      assert :ok = Boot.run(store, now: @now)

      assert Enum.all?(files, fn name ->
               File.exists?(Path.join(ctx.gateway, name <> ".imported"))
             end)

      refute Enum.any?(files, &File.exists?(Path.join(ctx.gateway, &1)))
      assert receipt!(ctx)["completed_at"] =~ ~r/\A\d{4}-\d{2}-\d{2}T/
      assert snapshot(ctx) == before
    end
  end

  test "a crash after the last move but before the receipt is marked complete replays nothing",
       ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)

    rewind!(ctx, [])

    assert :ok = Boot.run(store, now: @now)
    assert snapshot(ctx) == before
    assert receipt!(ctx)["completed_at"] =~ ~r/\A\d{4}-\d{2}-\d{2}T/
  end

  test "cleanup errors allow for earlier moves and direct the owner to resume", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)

    rewind!(ctx, ["docker.json"])
    source = Path.join(ctx.gateway, "docker.json")
    destination = source <> ".imported"
    File.write!(destination, "conflict")
    assert {:error, {:import_conflict, ^destination, _} = reason} = Boot.run(store, now: @now)
    assert File.exists?(Path.join(ctx.gateway, "bearer-tokens.json.imported"))
    assert receipt!(ctx)["completed_at"] == nil

    for failure <- [
          reason,
          {:import_digest_mismatch, source},
          {:import_unsafe_source, source, "unsafe"},
          {:import_missing, source, "missing"},
          {:import_rename_failed, source, :eacces}
        ] do
      message = Boot.describe(failure)
      assert message =~ "Cleanup may be partial"
      assert message =~ "receipt remains pending"
      refute message =~ "nothing was renamed"
      refute message =~ "rename it by hand"
    end

    File.rm!(destination)
    assert :ok = Boot.run(store, now: @now)
    assert snapshot(ctx) == before
    assert receipt!(ctx)["completed_at"]
  end

  test "an interrupted move finishes from the inode both names hold", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)

    # A crash between the link and the unlink: the source and its renamed
    # copy hold one inode.
    rewind!(ctx, ["docker.json"])
    source = Path.join(ctx.gateway, "docker.json")
    destination = source <> ".imported"
    assert :ok = :file.make_link(source, destination)

    assert :ok = Boot.run(store, now: @now)

    refute File.exists?(source)
    assert File.exists?(destination)
    assert receipt!(ctx)["completed_at"] =~ ~r/\A\d{4}-\d{2}-\d{2}T/
    assert snapshot(ctx) == before
  end

  test "a changed source halts the resumption and moves nothing", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)
    rewind!(ctx, Import.files())

    bearer = Path.join(ctx.gateway, "bearer-tokens.json")
    File.write!(bearer, File.read!(bearer) <> " ")

    assert {:error, {:import_digest_mismatch, ^bearer} = reason} = Boot.run(store, now: @now)
    assert Boot.describe(reason) =~ "does not match the digest"

    # Every entry is verified before a move starts, so nothing moved.
    assert Enum.all?(Import.files(), &File.exists?(Path.join(ctx.gateway, &1)))

    assert Enum.all?(Import.files(), fn name ->
             not File.exists?(Path.join(ctx.gateway, name <> ".imported"))
           end)

    assert receipt!(ctx)["completed_at"] == nil
    assert snapshot(ctx) == before
  end

  test "a changed renamed copy halts the resumption", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)

    # The trust copy stays renamed while the rest replay; its bytes change.
    rewind!(ctx, ["bearer-tokens.json", "trust-token-redemptions.json", "docker.json"])
    trust = Path.join(ctx.gateway, "trust-tokens.json.imported")
    File.write!(trust, File.read!(trust) <> " ")

    assert {:error, {:import_digest_mismatch, ^trust} = reason} = Boot.run(store, now: @now)
    assert Boot.describe(reason) =~ "does not match the digest"

    assert File.exists?(Path.join(ctx.gateway, "bearer-tokens.json"))
    refute File.exists?(Path.join(ctx.gateway, "bearer-tokens.json.imported"))
    assert snapshot(ctx) == before
  end

  test "a missing pair halts the resumption", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)
    rewind!(ctx, Import.files())

    missing = Path.join(ctx.gateway, "docker.json")
    File.rm!(missing)

    assert {:error, {:import_missing, ^missing, detail}} = Boot.run(store, now: @now)
    assert detail =~ "neither docker.json nor docker.json.imported exists"

    # Nothing moved while the missing pair was found.
    assert File.exists?(Path.join(ctx.gateway, "bearer-tokens.json"))
    refute File.exists?(Path.join(ctx.gateway, "bearer-tokens.json.imported"))
    assert snapshot(ctx) == before
  end

  test "a conflicting destination halts the resumption", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)
    rewind!(ctx, Import.files())

    source = Path.join(ctx.gateway, "docker.json")
    destination = source <> ".imported"
    File.write!(destination, "a copy from elsewhere")

    assert {:error, {:import_conflict, ^destination, detail}} = Boot.run(store, now: @now)
    assert detail =~ "both exist"

    assert File.read!(source) =~ "schema_version"
    assert File.read!(destination) == "a copy from elsewhere"
    assert snapshot(ctx) == before
  end

  test "distinct files with identical bytes still conflict", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)
    rewind!(ctx, Import.files())

    # The same bytes in a second file: not an interrupted move, so the pair
    # conflicts and both names stay.
    source = Path.join(ctx.gateway, "docker.json")
    destination = source <> ".imported"
    File.write!(destination, File.read!(source))

    assert {:error, {:import_conflict, ^destination, detail}} = Boot.run(store, now: @now)
    assert detail =~ "both exist"

    assert File.read!(source) == File.read!(destination)
    assert File.exists?(source)
    assert snapshot(ctx) == before
  end

  test "an unexpected legacy file halts the resumption", ctx do
    {_token, bearer} = token!("owner", ["incus.read"], expires_at: ~U[2036-12-11 10:00:00Z])
    write!(ctx, "bearer-tokens.json", %{"schema_version" => 1, "tokens" => [bearer]})

    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)

    # A crash replays the one recorded move; meanwhile a legacy file the
    # receipt does not name appears.
    rewind!(ctx, ["bearer-tokens.json"])
    unexpected = Path.join(ctx.gateway, "trust-tokens.json")
    File.write!(unexpected, "{}")
    File.chmod!(unexpected, 0o600)

    assert {:error, {:import_unexpected_source, ^unexpected} = reason} =
             Boot.run(store, now: @now)

    assert Boot.describe(reason) =~ "does not name it"

    # Nothing moved: the recorded file is still at its original name.
    assert File.exists?(Path.join(ctx.gateway, "bearer-tokens.json"))
    refute File.exists?(Path.join(ctx.gateway, "bearer-tokens.json.imported"))
    assert receipt!(ctx)["completed_at"] == nil
  end

  test "a stray renamed copy refuses a completed import", ctx do
    {_token, bearer} = token!("owner", ["incus.read"], expires_at: ~U[2036-12-11 10:00:00Z])
    write!(ctx, "bearer-tokens.json", %{"schema_version" => 1, "tokens" => [bearer]})

    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)

    # A renamed copy of a file the import never named.
    stray = Path.join(ctx.gateway, "docker.json.imported")
    File.write!(stray, "{}")
    File.chmod!(stray, 0o600)

    assert {:error, {:import_unexpected_source, ^stray} = reason} = Boot.run(store, now: @now)
    assert Boot.describe(reason) =~ "does not name it"
    assert File.exists?(stray)
  end

  test "a stray renamed copy refuses the import before it commits", ctx do
    {_token, bearer} = token!("owner", ["incus.read"], expires_at: ~U[2036-12-11 10:00:00Z])
    write!(ctx, "bearer-tokens.json", %{"schema_version" => 1, "tokens" => [bearer]})

    stray = Path.join(ctx.gateway, "docker.json.imported")
    File.write!(stray, "{}")
    File.chmod!(stray, 0o600)

    store = repo!(ctx)
    docker = Path.join(ctx.gateway, "docker.json")

    assert {:error, {:import_malformed, ^docker, "docker.json.imported already exists"}} =
             Boot.run(store, now: @now)

    assert Store.run(ctx.config, fn -> Repo.query!("SELECT * FROM store_info").rows end) == []
    assert File.read!(stray) == "{}"
    assert File.exists?(Path.join(ctx.gateway, "bearer-tokens.json"))
  end

  test "a store the earlier release imported starts on without legacy files", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)

    # The marker without a receipt is the earlier release's import.
    Store.run(ctx.config, fn ->
      Repo.query!("DELETE FROM store_info WHERE key = 'import_receipt'")
    end)

    assert :ok = Boot.run(store, now: @now)
    assert snapshot(ctx) == before
    assert listing(ctx) -- ["macus.db", "macus.db-shm", "macus.db-wal"] == renamed_listing()
  end

  test "a marker-only store with a legacy file refuses without renaming or reimporting", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)

    Store.run(ctx.config, fn ->
      Repo.query!("DELETE FROM store_info WHERE key = 'import_receipt'")
    end)

    File.rename!(
      Path.join(ctx.gateway, "bearer-tokens.json.imported"),
      Path.join(ctx.gateway, "bearer-tokens.json")
    )

    path = Path.join(ctx.gateway, "bearer-tokens.json")
    assert {:error, {:import_unimported, ^path} = reason} = Boot.run(store, now: @now)
    assert Boot.describe(reason) =~ "move it aside"

    # The file was not renamed and nothing was imported again.
    assert File.exists?(path)
    refute File.exists?(path <> ".imported")
    assert snapshot(ctx) == before
  end

  test "a store with records but no marker or receipt refuses", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)

    Store.run(ctx.config, fn -> Repo.query!("DELETE FROM store_info") end)

    assert {:error, {:import_unrecorded, tables}} = Boot.run(store, now: @now)
    assert "bearer_tokens" in tables and "trust_tokens" in tables and "docker_engines" in tables
    assert Boot.describe({:import_unrecorded, tables}) =~ "no import marker or receipt"
    assert snapshot(ctx) == before
  end

  test "a receipt the build cannot read refuses", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)

    Store.run(ctx.config, fn ->
      Repo.query!("UPDATE store_info SET value = '{\"entries\": 7}' WHERE key = 'import_receipt'")
    end)

    assert {:error, {:import_receipt_invalid, _} = reason} = Boot.run(store, now: @now)
    assert Boot.describe(reason) =~ "cannot be read"
    assert snapshot(ctx) == before
  end

  test "a receipt without the marker refuses", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    assert :ok = Boot.run(store, now: @now)
    before = snapshot(ctx)

    Store.run(ctx.config, fn -> Repo.query!("DELETE FROM store_info WHERE key = 'imported'") end)

    assert {:error, {:import_receipt_orphan} = reason} = Boot.run(store, now: @now)
    assert Boot.describe(reason) =~ "without the imported marker"
    assert snapshot(ctx) == before
  end

  test "an import whose facts do not save rolls the whole import back", ctx do
    write_stores!(ctx)
    store = repo!(ctx)
    {:ok, _migrated} = Store.run(ctx.config, fn -> Store.Migrator.migrate(store, @now) end)

    # A trigger that ignores every insert of the import facts: the store
    # must not keep the records without the marker and receipt.
    Store.run(ctx.config, fn ->
      Repo.query!(
        "CREATE TRIGGER ignore_facts BEFORE INSERT ON store_info BEGIN SELECT RAISE(IGNORE); END"
      )
    end)

    assert {:error, {:import_facts_unsaved, _} = reason} = Boot.run(store, now: @now)
    assert Boot.describe(reason) =~ "rolled back"

    assert all(ctx, BearerToken) == [] and all(ctx, TrustToken) == [] and
             all(ctx, DockerEngine) == []

    assert Store.run(ctx.config, fn -> Repo.query!("SELECT * FROM store_info").rows end) == []

    # Every file was left in place.
    assert Enum.all?(Import.files(), &File.exists?(Path.join(ctx.gateway, &1)))
  end
end
