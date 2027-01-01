defmodule Macus.Store.RenameOwnerGrantsRecordsTest do
  # A store from before the records of owner grants documents got their new names.
  use ExUnit.Case, async: true

  alias Macus.{Configuration, Repo, Store}

  alias Macus.Store.{
    Actor,
    Governed,
    Migrations,
    Migrator,
    SeenOwnerGrant,
    SeenOwnerGrants,
    SentOwnerGrant,
    SentOwnerGrants
  }

  alias Macus.TestSupport.StoreFixtures

  @renamed 20_270_101_000_001
  @at "2026-12-31T00:00:00.000000Z"
  @tables %{
    "policy_changes" => "sent_owner_grants",
    "policy_change_events" => "sent_owner_grant_events",
    "owner_documents" => "seen_owner_grants",
    "owner_document_events" => "seen_owner_grant_events"
  }

  setup do
    root = Path.join(System.tmp_dir!(), "macus-renamed-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    before = Enum.reject(Migrations.all(), fn {version, _} -> version >= @renamed end)
    store = StoreFixtures.start!(state, uid, migrations: before)

    # As an earlier Macus wrote them, with a gap in the numbers.
    Store.run(state, fn ->
      system = Actor.system().id

      for {id, revision, state} <- [{3, 7, "superseded"}, {5, 8, "activated"}],
          do:
            insert!("policy_changes",
              id: id,
              revision: revision,
              digest: "sha256:#{revision}",
              approvers: ~s(["agents"]),
              current_state: state,
              lock_version: 1
            )

      for {id, parent, name} <- [{2, 3, "send"}, {4, 3, "supersede"}, {6, 5, "activate"}],
          do: insert!("policy_change_events", event(system, id, name, policy_change_id: parent))

      for {id, revision, state} <- [{4, 7, "replaced"}, {9, 8, "present"}],
          do:
            insert!("owner_documents",
              id: id,
              revision: revision,
              digest: "sha256:#{revision}",
              names: ~s({"projects":{"agents":[]}}),
              current_state: state
            )

      for {id, parent, name} <- [{1, 4, "see"}, {2, 4, "replace"}, {3, 9, "see"}],
          do: insert!("owner_document_events", event(system, id, name, owner_document_id: parent))
    end)

    %{state: state, store: store}
  end

  test "every row stays, with its number and its events", ctx do
    run(ctx, fn ->
      before = Map.new(@tables, fn {old, new} -> {new, rows(old)} end)
      assert Enum.map(before, fn {_, rows} -> length(rows) end) |> Enum.sort() == [2, 2, 3, 3]
      migrate!(ctx)
      assert Map.new(Map.values(@tables), &{&1, rows(&1)}) == before

      assert [%{id: 3}, %{id: 5, revision: 8, approvers: ["agents"]}] = Repo.all(SentOwnerGrant)
      assert SentOwnerGrants.approvers(8, "sha256:8") == ["agents"]
      assert %{id: 9, names: %{"projects" => %{"agents" => []}}} = SeenOwnerGrants.present()

      assert events(SentOwnerGrant.Event, :sent_owner_grant) ==
               [{2, "send", 7}, {4, "supersede", 7}, {6, "activate", 8}]

      assert events(SeenOwnerGrant.Event, :seen_owner_grant) ==
               [{1, "see", 7}, {2, "replace", 7}, {3, "see", 8}]
    end)
  end

  test "nothing has an old name any more", ctx do
    run(ctx, fn ->
      assert %{"index" => 6, "table" => 4, "trigger" => 8} = before = objects(Map.keys(@tables))
      migrate!(ctx)
      assert objects(Map.values(@tables)) == before

      # SQLite keeps only the names of foreign keys, which nothing uses.
      assert Repo.query!(
               "SELECT name FROM sqlite_master WHERE name LIKE '%policy_change%' " <>
                 "OR name LIKE '%owner_document%' OR (type <> 'table' AND " <>
                 "(sql LIKE '%policy_change%' OR sql LIKE '%owner_document%'))"
             ).rows == []
    end)
  end

  test "the records are protected as before", ctx do
    run(ctx, fn ->
      migrate!(ctx)

      for {sql, message} <- [
            {"UPDATE sent_owner_grants SET approvers = '[]'",
             "sent_owner_grants keeps its approvers"},
            {"DELETE FROM sent_owner_grants", "sent_owner_grants refuses DELETE"},
            {"UPDATE sent_owner_grant_events SET name = 'x'",
             "sent_owner_grant_events refuses UPDATE"},
            {"DELETE FROM sent_owner_grant_events", "sent_owner_grant_events refuses DELETE"},
            {"UPDATE seen_owner_grants SET revision = 1", "seen_owner_grants keeps its values"},
            {"UPDATE seen_owner_grants SET digest = 'x'", "seen_owner_grants keeps its values"},
            {"UPDATE seen_owner_grants SET names = '{}'", "seen_owner_grants keeps its values"},
            {"DELETE FROM seen_owner_grants", "seen_owner_grants refuses DELETE"},
            {"UPDATE seen_owner_grant_events SET name = 'x'",
             "seen_owner_grant_events refuses UPDATE"},
            {"DELETE FROM seen_owner_grant_events", "seen_owner_grant_events refuses DELETE"},
            # One record of a revision, and one document that exOS has now.
            {"UPDATE sent_owner_grants SET revision = 8",
             "UNIQUE constraint failed: sent_owner_grants.revision"},
            {"UPDATE seen_owner_grants SET current_state = 'present'",
             "UNIQUE constraint failed: seen_owner_grants.current_state"}
          ] do
        assert {:error, %Exqlite.Error{message: ^message}} = Repo.query(sql), sql
      end
    end)
  end

  test "each event still belongs to its record and its actor", ctx do
    run(ctx, fn ->
      migrate!(ctx)
      assert Repo.query!("PRAGMA foreign_keys").rows == [[1]]
      assert Repo.query!("PRAGMA foreign_key_check").rows == []
      system = Actor.system().id

      for name <- ["sent_owner_grant", "seen_owner_grant"] do
        keys = Repo.query!("PRAGMA foreign_key_list(#{name}_events)").rows

        assert keys
               |> Enum.map(fn [_, _, to, key, id, _, drop, _] -> {to, key, id, drop} end)
               |> Enum.sort() ==
                 [
                   {"actors", "actor_id", "id", "RESTRICT"},
                   {name <> "s", name <> "_id", "id", "RESTRICT"}
                 ]
                 |> Enum.sort()

        key = String.to_existing_atom(name <> "_id")

        for {actor, parent} <- [{system, 99}, {99, 5}] do
          assert_raise Exqlite.Error, ~r/FOREIGN KEY constraint failed/, fn ->
            insert!(name <> "_events", event(actor, 50, "x", [{key, parent}]))
          end
        end
      end
    end)
  end

  test "Macus goes on with them", ctx do
    run(ctx, fn ->
      migrate!(ctx)
      assert SentOwnerGrants.after_sent() == 9
      sent = SentOwnerGrants.create!(9, "sha256:9", ["builds"])
      # No number comes again.
      assert sent.id == 6
      assert SentOwnerGrants.open?()
      assert %{current_state: "activated"} = SentOwnerGrants.answer!(sent, "activate")
      assert %{id: 9} = SeenOwnerGrants.seen!(8, "sha256:8", %{})
      assert %{id: 10} = SeenOwnerGrants.seen!(9, "sha256:9", %{})
      assert Repo.get!(SeenOwnerGrant, 9).current_state == "replaced"

      assert List.last(events(SentOwnerGrant.Event, :sent_owner_grant)) == {8, "activate", 9}
      assert List.last(events(SeenOwnerGrant.Event, :seen_owner_grant)) == {5, "see", 9}
      assert {:error, _} = Governed.transition(sent, Actor.system(), "activate")
    end)
  end

  defp run(ctx, work), do: Store.run(ctx.state, work)

  defp migrate!(ctx) do
    assert {:ok, %{applied: [@renamed | _later]}} =
             Migrator.migrate(%{ctx.store | migrations: nil}, DateTime.utc_now())
  end

  defp insert!(table, fields) do
    fields = fields ++ [inserted_at: @at, updated_at: @at]
    marks = Enum.map_join(fields, ", ", fn _ -> "?" end)

    Repo.query!(
      "INSERT INTO #{table} (#{Enum.join(Keyword.keys(fields), ", ")}) VALUES (#{marks})",
      Keyword.values(fields)
    )
  end

  defp event(actor, id, name, parent),
    do: [id: id, actor_id: actor, domain: "transitions", name: name, metadata: "{}"] ++ parent

  defp rows(table), do: Repo.query!("SELECT * FROM #{table} ORDER BY id").rows

  # How many objects of each kind the tables have, without those of SQLite.
  defp objects(tables) do
    Repo.query!("SELECT type, tbl_name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'").rows
    |> Enum.filter(fn [_, table] -> table in tables end)
    |> Enum.frequencies_by(&hd/1)
  end

  # The number and the name of each event, with the revision of its record.
  defp events(schema, parent) do
    schema
    |> Repo.all()
    |> Repo.preload(parent)
    |> Enum.sort_by(& &1.id)
    |> Enum.map(&{&1.id, &1.name, Map.fetch!(&1, parent).revision})
  end
end
