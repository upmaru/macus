defmodule Macus.Store.CreateOwnerGrantsTest do
  # A store from before there was one record for each owner grants document.
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Access.{Agents, Projects}
  alias Macus.ExOS.{Client, Key, OwnerGrantsDelivery}

  alias Macus.Store.{
    Actor,
    ExOSBaseline,
    ExOSBaselines,
    Migrations,
    Migrator,
    OwnerGrant,
    OwnerGrants,
    WorkloadRoutes
  }

  alias Macus.TestSupport.{ExOSPolicy, ExOSRouter, StoreFixtures}

  @version 20_270_101_000_001
  @none {0, nil}

  # The events with which an earlier Macus brought a document into each state.
  @answers %{
    "sent" => [],
    "activated" => ["activate"],
    "refused" => ["refuse"],
    "unanswered" => ["lose"],
    "superseded" => ["lose", "supersede"]
  }

  setup do
    root = Path.join(System.tmp_dir!(), "mcg-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    before = Enum.reject(Migrations.all(), fn {version, _} -> version >= @version end)
    store = StoreFixtures.start!(state, uid, migrations: before)
    %{state: state, store: store, uid: uid, clock: :counters.new(1, [])}
  end

  # Which of them exOS had when Macus looked last, next to a document in each state
  # that exOS never had, and one in each state that it had at some time.
  for now <- [:never_looked, :none, :other | Map.keys(@answers)] do
    @tag now: now
    test "each document is one record, with what exOS had last: #{now}", %{now: now} = ctx do
      run(ctx, fn ->
        states = Map.keys(@answers)

        # {state at Macus, revision, whether exOS had it}
        sent =
          for {seen?, tens} <- [{false, 1}, {true, 2}], {state, one} <- Enum.with_index(states) do
            revision = tens * 10 + one
            sent!(ctx, {revision, digest(revision)}, state)
            {state, revision, seen?}
          end

        if now in states, do: sent!(ctx, {30, digest(30)}, now)

        earlier = [@none, {5, digest(5)}, {20, "sha256:rival"}, @none]
        had = for {_, revision, true} <- sent, do: {revision, digest(revision)}

        unless now == :never_looked do
          # One of them twice, and then another time as the last.
          for {document, n} <- Enum.with_index(earlier ++ had ++ [hd(had)]),
              do: seen!(ctx, document, names(n), "replaced")
        end

        last =
          case now do
            :never_looked -> nil
            :none -> @none
            :other -> {5, digest(5)}
            _ -> {30, digest(30)}
          end

        if last, do: seen!(ctx, last, names(99), "present")
        before = old_events()
        migrate!(ctx)

        # What Macus sent.
        for {state, revision, seen?} <- sent do
          assert [grant] = grants(revision, digest(revision))
          seen? = seen? and now != :never_looked
          expected = if seen? or state == "activated", do: "replaced", else: state
          assert {state, seen?, grant.current_state} == {state, seen?, expected}
          assert {grant.from_macus, grant.approvers} == {true, ["p#{revision}"]}
          assert is_nil(grant.names) != seen?
        end

        # What somebody else wrote, and no document.
        unless now == :never_looked do
          for {revision, digest} = document <- Enum.uniq(earlier) do
            assert [grant] = grants(revision, digest)
            state = if document == last, do: "active", else: "replaced"
            assert {grant.from_macus, grant.approvers} == {false, []}
            assert {document, grant.current_state} == {document, state}
          end

          # As it was the last time.
          assert [%{names: names}] = grants(20, digest(20))
          assert names == names(length(earlier ++ had))
        end

        # What exOS has.
        active = OwnerGrants.active()
        assert (active && {active.revision, active.digest}) == last
        if last, do: assert(active.names == names(99))

        documents = Enum.uniq(for event <- before, do: event.document)
        assert Repo.aggregate(OwnerGrant, :count) == length(documents)
        assert new_events() == before
        assert Enum.map(before, & &1.at) == Enum.sort(Enum.map(before, & &1.at))
        whole!()
      end)
    end
  end

  test "what Macus sent keeps its number, and no number comes again", ctx do
    run(ctx, fn ->
      for revision <- 1..3, do: sent!(ctx, {revision, digest(revision)}, "activated")
      seen!(ctx, {2, "sha256:x"}, %{}, "replaced")
      seen!(ctx, {3, digest(3)}, %{}, "present")
      numbers = Repo.query!("SELECT id, revision FROM policy_changes ORDER BY id").rows
      migrate!(ctx)
      [[1, 1], [2, 2], [3, 3]] = numbers
      assert Enum.map(Repo.all(OwnerGrant), &[&1.id, &1.revision]) == numbers ++ [[4, 2]]

      assert OwnerGrants.after_sent() == 4
      assert %{id: 5, current_state: "sent"} = grant = OwnerGrants.create!(4, digest(4), ["a"])
      assert %{id: 5, current_state: "active"} = OwnerGrants.seen!(4, digest(4), %{})
      assert Repo.get!(OwnerGrant, 3).current_state == "replaced"
      assert OwnerGrants.approvers(4, digest(4)) == grant.approvers
      assert OwnerGrants.refused?() == false
      whole!()
    end)
  end

  test "the events are in the order of time, and of each old table if the clock went back", ctx do
    run(ctx, fn ->
      sent!(ctx, {1, digest(1)}, "activated")
      seen!(ctx, {1, digest(1)}, %{}, "replaced")
      sent!(ctx, {2, digest(2)}, "refused")
      :counters.add(ctx.clock, 1, 1_000)
      seen!(ctx, {3, digest(3)}, %{}, "replaced")
      :counters.sub(ctx.clock, 1, 1_000)
      seen!(ctx, {4, digest(4)}, %{}, "present")
      sent!(ctx, {5, digest(5)}, "superseded")
      migrate!(ctx)
      names = for event <- new_events(), do: {elem(event.document, 0), event.name}

      assert names == [
               {1, "send"},
               {1, "activate"},
               {1, "see"},
               {1, "replace"},
               {2, "send"},
               {2, "refuse"},
               {5, "send"},
               {5, "lose"},
               {5, "supersede"},
               {3, "see"},
               {3, "replace"},
               {4, "see"}
             ]
    end)
  end

  test "an empty store has the new tables and nothing of the old ones", ctx do
    run(ctx, fn ->
      migrate!(ctx)
      assert {Repo.all(OwnerGrant), Repo.all(OwnerGrant.Event)} == {[], []}
      assert {OwnerGrants.active(), OwnerGrants.sent?()} == {nil, false}
      whole!()

      objects =
        Repo.query!(
          "SELECT type, name FROM sqlite_master WHERE tbl_name LIKE 'owner_grant%' " <>
            "AND name NOT LIKE 'sqlite_%' ORDER BY type, name"
        ).rows

      assert objects == [
               ["index", "owner_grant_events_actor_id_index"],
               ["index", "owner_grant_events_owner_grant_id_index"],
               ["index", "owner_grants_document"],
               ["index", "owner_grants_one"],
               ["index", "owner_grants_sent"],
               ["table", "owner_grant_events"],
               ["table", "owner_grants"],
               ["trigger", "owner_grant_events_no_delete"],
               ["trigger", "owner_grant_events_no_update"],
               ["trigger", "owner_grants_names_fixed"],
               ["trigger", "owner_grants_no_delete"],
               ["trigger", "owner_grants_values_fixed"]
             ]
    end)
  end

  test "the records are protected", ctx do
    run(ctx, fn ->
      sent!(ctx, {1, digest(1)}, "refused")
      sent!(ctx, {2, digest(2)}, "activated")
      seen!(ctx, {1, "sha256:x"}, %{}, "replaced")
      seen!(ctx, {2, digest(2)}, %{}, "present")
      migrate!(ctx)

      for {sql, message} <- [
            {"UPDATE owner_grants SET revision = 9", "owner_grants keeps its values"},
            {"UPDATE owner_grants SET digest = 'x'", "owner_grants keeps its values"},
            {"UPDATE owner_grants SET from_macus = 0", "owner_grants keeps its values"},
            {"UPDATE owner_grants SET approvers = '[]'", "owner_grants keeps its values"},
            {"UPDATE owner_grants SET names = '{}'", "owner_grants keeps its names"},
            {"DELETE FROM owner_grants", "owner_grants refuses DELETE"},
            {"UPDATE owner_grant_events SET name = 'x'", "owner_grant_events refuses UPDATE"},
            {"DELETE FROM owner_grant_events", "owner_grant_events refuses DELETE"},
            {"UPDATE owner_grants SET current_state = 'active'",
             "UNIQUE constraint failed: owner_grants.current_state"}
          ] do
        assert {:error, %Exqlite.Error{message: ^message}} = Repo.query(sql), sql
      end

      keys = Repo.query!("PRAGMA foreign_key_list(owner_grant_events)").rows

      assert Enum.sort(for [_, _, to, key, id, _, drop, _] <- keys, do: {to, key, id, drop}) == [
               {"actors", "actor_id", "id", "RESTRICT"},
               {"owner_grants", "owner_grant_id", "id", "RESTRICT"}
             ]
    end)
  end

  describe "the first look at exOS" do
    setup ctx do
      StoreFixtures.projects!(ctx.state, ctx.uid, ["agents"])
      {:ok, key} = Key.create(ctx.state, ctx.uid)

      {:ok, client} =
        Client.new(ctx.state, ctx.uid,
          key: key,
          gateway: "macus",
          audience: "vz",
          target: "vz-1",
          domain: "macus.internal"
        )

      seed = %{
        "version" => 1,
        "host_id" => "vz",
        "domain" => "macus.internal",
        "targets" => ["vz", "vz-1"],
        "gateways" => [%{"id" => "macus", "keys" => [Key.seed_entry(key)]}]
      }

      policy = start_supervised!({ExOSPolicy, []})
      path = Configuration.exos_socket(ctx.state)
      handler = ExOSPolicy.handler(policy)
      start_supervised!({ExOSRouter, path: path, seed: seed, handler: handler})

      # What exOS has: nothing for an agent, but an entry for each project.
      projects = ["agents", "closed"]
      selector = hd(ExOSPolicy.baseline()["approvers"])

      document = %{
        "format" => "exos-policy/1",
        "kind" => "owner_grants",
        "issuer" => "macus:owner",
        "target" => "vz",
        "revision" => 7,
        "grants" => [],
        "approvers" => for(project <- projects, do: %{selector | "namespaces" => [project]}),
        "operator_readers" => ExOSPolicy.baseline()["operator_readers"]
      }

      baseline =
        update_in(ExOSPolicy.baseline(), ["approvers", Access.all(), "namespaces"], fn _ ->
          projects
        end)

      used = {7, ExOSPolicy.digest(document)}
      ExOSPolicy.set(policy, baseline: baseline, current: document, used: used)

      run(ctx, fn ->
        Repo.insert!(%ExOSBaseline{
          revision: 1,
          digest: "x",
          projects: projects,
          limits: %{},
          size: %{},
          current_state: "active"
        })
      end)

      %{client: client, policy: policy, document: used}
    end

    test "finds the document of a store that never recorded one", ctx do
      run(ctx, fn ->
        sent!(ctx, {6, digest(6)}, "activated")
        sent!(ctx, ctx.document, "activated")
        migrate!(ctx)
        # As before, Macus does not know what exOS has, and takes nothing away.
        assert [%{current_state: "replaced"}, %{id: id, current_state: "replaced"}] =
                 Repo.all(OwnerGrant)

        assert OwnerGrants.active() == nil
        assert ExOSBaselines.leaving?()
        refute ExOSBaselines.shorter?()

        look!(ctx)
        {revision, digest} = ctx.document
        assert [grant] = grants(revision, digest)
        # Macus has written both approvers itself, so it took out the closed one.
        assert {grant.id, grant.current_state} == {id, "replaced"}
        assert grant.names["projects"] == %{"agents" => [], "closed" => []}
        assert ["send", "activate", "activate", "replace"] = names_of(id)
        assert %{from_macus: true, approvers: ["agents"]} = OwnerGrants.active()
        assert namespaces(ctx) == ["agents"]
        whole!()
      end)
    end

    for state <- ["refused", "superseded", "unanswered"] do
      test "finds one that was #{state}", ctx do
        run(ctx, fn ->
          sent!(ctx, {6, digest(6)}, "activated")
          seen!(ctx, {6, digest(6)}, %{}, "present")
          sent!(ctx, ctx.document, unquote(state))
          migrate!(ctx)
          assert %{revision: 6} = OwnerGrants.active()
          look!(ctx)
          {revision, digest} = ctx.document
          assert [%{id: id, current_state: "replaced"}] = grants(revision, digest)
          assert ["activate", "replace"] = Enum.take(names_of(id), -2)
          assert %{from_macus: true, approvers: ["agents"]} = OwnerGrants.active()
          assert namespaces(ctx) == ["agents"]
        end)
      end
    end

    test "finds one of somebody else, and leaves its entries", ctx do
      run(ctx, fn ->
        sent!(ctx, {6, digest(6)}, "activated")
        migrate!(ctx)
        assert OwnerGrants.active() == nil
        look!(ctx)
        assert [%{current_state: "replaced"}, active] = Repo.all(OwnerGrant)
        assert OwnerGrants.active() == active
        assert {{active.revision, active.digest}, active.from_macus} == {ctx.document, false}
        assert Map.keys(active.names["projects"]) == ["agents", "closed"]
        assert namespaces(ctx) == ["agents", "closed"]
      end)
    end

    test "finds none", ctx do
      run(ctx, fn ->
        sent!(ctx, {6, digest(6)}, "activated")
        migrate!(ctx)
        ExOSPolicy.set(ctx.policy, current: nil)
        look!(ctx)
        assert [%{current_state: "replaced"}, %{digest: nil} = none | _] = Repo.all(OwnerGrant)
        assert {none.revision, none.from_macus} == {0, false}
      end)
    end
  end

  def client(client), do: {:ok, client}

  # One start of the process that compares with exOS, and its stop.
  defp look!(ctx) do
    {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos")
    assert {Projects.list(), Agents.list()} == {["agents"], []}
    client = {__MODULE__, :client, [ctx.client]}
    opts = [state: ctx.state, uid: ctx.uid, client: client, interval_ms: 3_600_000]

    assert %{outcome: :ok} =
             {OwnerGrantsDelivery, opts} |> start_supervised!() |> :sys.get_state()

    :ok = stop_supervised(OwnerGrantsDelivery)
  end

  defp namespaces(ctx),
    do: Enum.flat_map(ExOSPolicy.document(ctx.policy)["approvers"], & &1["namespaces"])

  defp names_of(id) do
    Repo.query!("SELECT name FROM owner_grant_events WHERE owner_grant_id = ? ORDER BY id", [id]).rows
    |> List.flatten()
  end

  defp run(ctx, work), do: Store.run(ctx.state, work)

  defp migrate!(ctx) do
    assert {:ok, %{applied: [@version | _later]}} =
             Migrator.migrate(%{ctx.store | migrations: nil}, DateTime.utc_now())
  end

  # Nothing is left of the old tables, and no key is open.
  defp whole! do
    for name <- ["policy_change", "owner_document"],
        do:
          assert(
            Repo.query!("SELECT name FROM sqlite_master WHERE name LIKE ? OR sql LIKE ?", [
              "%#{name}%",
              "%#{name}%"
            ]).rows == []
          )

    assert Repo.query!("PRAGMA foreign_keys").rows == [[1]]
    assert Repo.query!("PRAGMA foreign_key_check").rows == []
    assert Repo.query!("PRAGMA integrity_check").rows == [["ok"]]
  end

  defp grants(revision, digest),
    do: Enum.filter(Repo.all(OwnerGrant), &({&1.revision, &1.digest} == {revision, digest}))

  defp digest(revision), do: "sha256:#{revision}"
  defp names(n), do: %{"projects" => %{"n#{n}" => ["grants/x"]}}

  # As an earlier Macus wrote them. Each event has its own time.
  defp sent!(ctx, {revision, digest}, state) do
    id =
      insert!(ctx, "policy_changes",
        revision: revision,
        digest: digest,
        approvers: if(revision == 7, do: ~s(["agents","closed"]), else: ~s(["p#{revision}"])),
        current_state: state,
        lock_version: length(@answers[state])
      )

    events = ["send" | @answers[state]]
    for name <- events, do: event!(ctx, "policy_change", id, name)
  end

  defp seen!(ctx, {revision, digest}, names, state) do
    id =
      insert!(ctx, "owner_documents",
        revision: revision,
        digest: digest,
        names: Jason.encode!(names),
        current_state: state
      )

    event!(ctx, "owner_document", id, "see")
    if state == "replaced", do: event!(ctx, "owner_document", id, "replace")
  end

  defp event!(ctx, record, id, name) do
    comment = if name in ["refuse", "lose"], do: "code_#{id}"
    actor = if rem(id, 2) == 0, do: Actor.system(), else: Actor.owner(ctx.uid)

    insert!(ctx, record <> "_events", [
      {String.to_atom(record <> "_id"), id},
      actor_id: actor.id,
      domain: "transitions",
      name: name,
      metadata: Jason.encode!(%{comment: comment, parameters: %{}, changes: %{to: name}})
    ])
  end

  defp insert!(ctx, table, fields) do
    :counters.add(ctx.clock, 1, 1)
    at = ~U[2026-12-31 00:00:00.000000Z] |> DateTime.add(:counters.get(ctx.clock, 1))
    fields = fields ++ [inserted_at: DateTime.to_iso8601(at), updated_at: DateTime.to_iso8601(at)]
    marks = Enum.map_join(fields, ", ", fn _ -> "?" end)

    columns = Enum.join(Keyword.keys(fields), ", ")
    sql = "INSERT INTO #{table} (#{columns}) VALUES (#{marks}) RETURNING id"
    [[id]] = Repo.query!(sql, Keyword.values(fields)).rows
    id
  end

  # Each event with the document that it is about, in the order of time.
  defp old_events do
    for(
      [record, parent] <- [
        ["policy_change", "policy_changes"],
        ["owner_document", "owner_documents"]
      ],
      do: events(record <> "_events", record <> "_id", parent)
    )
    |> Enum.concat()
    |> Enum.sort_by(& &1.at)
  end

  defp new_events, do: events("owner_grant_events", "owner_grant_id", "owner_grants")

  defp events(table, key, parent) do
    for [revision, digest, at, name | rest] <-
          Repo.query!(
            "SELECT p.revision, p.digest, e.inserted_at, e.name, e.actor_id, e.domain, " <>
              "e.metadata, e.updated_at FROM #{table} e JOIN #{parent} p ON p.id = e.#{key} " <>
              "ORDER BY e.id"
          ).rows,
        do: %{document: {revision, digest}, at: at, name: name, rest: rest}
  end
end
