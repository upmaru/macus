defmodule Macus.Store.CreateEventsTest do
  # A store from before there was one table for the events of all records.
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Store.{Actor, Event, Governed, Migrations, Migrator, TrustToken}
  alias Macus.TestSupport.StoreFixtures

  @version 20_270_102_000_001
  @columns "actor_id, domain, name, metadata, inserted_at, updated_at"

  setup do
    root = Path.join(System.tmp_dir!(), "mce-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    before = Enum.reject(Migrations.all(), fn {version, _} -> version >= @version end)
    store = StoreFixtures.start!(state, uid, migrations: before)
    %{state: state, store: store, uid: uid}
  end

  test "the events of all records are in one table, each as it was", ctx do
    run(ctx, fn ->
      tables = old_tables()
      assert length(tables) == 19

      # Each has events of two records, some at the same time as in other tables.
      for {{table, parent, key}, n} <- Enum.with_index(tables), {id, count} <- [{1, 2}, {2, n}] do
        row!(parent, id)

        for m <- 1..count//1,
            do: event!(table, key, id, "#{table}-#{id}-#{m}", 2 * id + m + div(n, 3))
      end

      before = for {table, parent, key} <- tables, into: %{}, do: {parent, rows(table, key)}
      assert Enum.all?(before, fn {_, rows} -> length(rows) >= 2 end)
      migrate!(ctx)

      after_ =
        for {_, parent, _} <- tables, into: %{}, do: {parent, rows("events", "record_id", parent)}

      # The same rows with the same values, in the order of each old table.
      assert after_ == before
      total = before |> Map.values() |> Enum.map(&length/1) |> Enum.sum()
      assert Repo.query!("SELECT count(*) FROM events").rows == [[total]]

      # Together in the order of time, then of the record's table, then as before.
      order = Repo.query!("SELECT inserted_at, record FROM events ORDER BY id").rows
      assert order == Enum.sort(order)
      whole!(tables)

      # The records of today read them.
      token = Repo.get!(TrustToken, 1)

      assert [%Event{metadata: metadata, name: "trust_token_events-1-1"} | _] =
               Repo.all(Event.of(token))

      assert metadata.changes == %{"current_state" => %{"from" => "a", "to" => "b"}}

      assert {metadata.comment, metadata.parameters} ==
               {"code",
                %{"n" => 3 + div(Enum.find_index(tables, &(elem(&1, 1) == "trust_tokens")), 3)}}
    end)
  end

  test "the events of one table keep their order if the clock went back", ctx do
    run(ctx, fn ->
      row!("bearer_tokens", 1)
      row!("trust_tokens", 1)

      for {table, name, at} <- [
            {"bearer_token", "a", 5},
            {"bearer_token", "b", 2},
            {"trust_token", "c", 3},
            {"bearer_token", "d", 6},
            {"trust_token", "e", 7}
          ],
          do: event!(table <> "_events", table <> "_id", 1, name, at)

      migrate!(ctx)

      assert Repo.query!("SELECT name FROM events ORDER BY id").rows == [
               ["c"],
               ["a"],
               ["b"],
               ["d"],
               ["e"]
             ]
    end)
  end

  test "an empty store has the new table and none of the old ones", ctx do
    run(ctx, fn ->
      tables = old_tables()
      migrate!(ctx)
      assert Repo.all(Event) == []
      whole!(tables)

      assert Repo.query!(
               "SELECT type, name FROM sqlite_master WHERE tbl_name = 'events' ORDER BY type, name"
             ).rows == [
               ["index", "events_actor_id_index"],
               ["index", "events_record_record_id_index"],
               ["table", "events"],
               ["trigger", "events_no_delete"],
               ["trigger", "events_no_update"]
             ]

      # It is used like any other.
      {:ok, _, token} = Store.BearerTokens.issue(ctx.uid, "ci", ["incus.read"])
      {:ok, _} = Governed.transition(token, Actor.system(), "expire")
      assert Enum.map(Repo.all(Event.of(token)), & &1.name) == ["issue", "expire"]
    end)
  end

  test "an upgraded store has the schema of a new one", ctx do
    new = Path.join(ctx.state.state_dir, "new")
    File.mkdir_p!(Path.join(new, "server"))
    for dir <- [new, Path.join(new, "server")], do: File.chmod!(dir, 0o700)
    {:ok, new} = Configuration.new(new)
    StoreFixtures.start!(new, ctx.uid)

    upgraded =
      run(ctx, fn ->
        {table, parent, key} = hd(old_tables())
        row!(parent, 1)
        event!(table, key, 1, "x", 1)
        migrate!(ctx)
        schema()
      end)

    assert upgraded == Store.run(new, &schema/0)
    assert ["table", "events" | _] = Enum.find(upgraded, &match?(["table", "events" | _], &1))
  end

  test "a migration that fails leaves the store as it was", ctx do
    run(ctx, fn ->
      [{table, parent, key} | _] = old_tables()
      row!(parent, 1)
      event!(table, key, 1, "x", 1)
      # Only a damaged store is without one of them.
      Repo.query!("DROP TABLE setup_run_events")
      before = {schema(), rows(table, key)}

      assert {:error, {:migration_failed, @version, message}} =
               Migrator.migrate(%{ctx.store | migrations: nil}, DateTime.utc_now())

      assert message =~ "setup_run_events"
      assert {schema(), rows(table, key)} == before
    end)
  end

  test "an earlier Macus refuses the upgraded store", ctx do
    run(ctx, fn ->
      migrate!(ctx)
      before = schema()
      {newest, _} = List.last(Migrations.all())
      assert {:error, {:store_too_new, ^newest}} = Migrator.migrate(ctx.store)
      assert schema() == before
    end)
  end

  defp run(ctx, work), do: Store.run(ctx.state, work)

  defp migrate!(ctx) do
    assert {:ok, %{applied: [@version | _later]}} =
             Migrator.migrate(%{ctx.store | migrations: nil}, DateTime.utc_now())
  end

  # Nothing is left of the old tables, and no key is open.
  defp whole!(tables) do
    for {table, _, _} <- tables do
      sql = "SELECT name FROM sqlite_master WHERE name LIKE ?1 OR sql LIKE ?1"
      assert Repo.query!(sql, ["%#{table}%"]).rows == []
    end

    assert old_tables() == []
    assert Repo.query!("PRAGMA foreign_keys").rows == [[1]]
    assert Repo.query!("PRAGMA foreign_key_check").rows == []
    assert Repo.query!("PRAGMA integrity_check").rows == [["ok"]]
  end

  # {table, the record's table, its key}, as the store itself says.
  defp old_tables do
    sql =
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE '%\\_events' ESCAPE '\\'"

    for [table] <- Repo.query!(sql).rows,
        [_, _, parent, key, "id" | _] <- Repo.query!("PRAGMA foreign_key_list(#{table})").rows,
        parent != "actors",
        do: {table, parent, key}
  end

  defp schema,
    do:
      Repo.query!("SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name").rows

  # A record with any value in each column that needs one, different for each ID.
  defp row!(table, id) do
    columns =
      for [_, name, type, needed, default, _] <- Repo.query!("PRAGMA table_info(#{table})").rows,
          name != "id" and needed == 1 and default == nil,
          do: {name, value(name, type, id)}

    fields = [{"id", id} | columns]
    names = Enum.map_join(fields, ", ", &elem(&1, 0))
    marks = Enum.map_join(fields, ", ", fn _ -> "?" end)

    Repo.query!(
      "INSERT OR IGNORE INTO #{table} (#{names}) VALUES (#{marks})",
      Enum.map(fields, &elem(&1, 1))
    )
  end

  # No state of the graphs, so that no rule about records in use applies.
  defp value("current_state", _type, id), do: "old-#{id}"
  defp value("operations", _type, _id), do: "[]"
  defp value("projects", _type, _id), do: "[]"
  defp value("scopes", _type, _id), do: "[]"
  defp value("address", _type, id), do: "h.example/#{id}"
  defp value("agent_image_id", _type, id), do: reference!("agent_images", id)
  defp value("agent_project_id", _type, id), do: reference!("agent_projects", id)
  defp value("bearer_token_id", _type, id), do: reference!("bearer_tokens", id)

  defp value(name, type, id) do
    cond do
      String.ends_with?(name, "_at") or name == "not_after" -> at(id)
      type == "INTEGER" -> id
      true -> "#{name}-#{id}"
    end
  end

  defp reference!(table, id) do
    row!(table, id)
    id
  end

  defp event!(table, key, id, name, at) do
    [[owner], [system]] = Repo.query!("SELECT id FROM actors ORDER BY id").rows
    actor = if rem(at, 2) == 0, do: owner, else: system
    # With white space that no version writes, so that a copy has to keep the bytes.
    metadata =
      ~s({"comment": "code",  "changes":{"current_state":{"from":"a","to":"b"}},"parameters":{"n":#{at}}})

    Repo.query!(
      "INSERT INTO #{table} (#{key}, #{@columns}) VALUES (?, ?, ?, ?, ?, ?, ?)",
      [id, actor, "domain-#{at}", name, metadata, at(at), at(at + 100)]
    )
  end

  defp at(n), do: ~U[2026-12-31 00:00:00.000000Z] |> DateTime.add(n) |> DateTime.to_iso8601()

  defp rows(table, key, record \\ nil) do
    where = if record, do: "WHERE record = '#{record}'", else: ""
    Repo.query!("SELECT #{key}, #{@columns} FROM #{table} #{where} ORDER BY id").rows
  end
end
