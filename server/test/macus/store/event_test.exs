defmodule Macus.Store.EventTest.Table do
  @moduledoc false
  # As each record had before: Eventful's own table for the events of one record.
  use Eventful, parent: {:agent_grant, Macus.Access.Grant}, actor: {:actor, Macus.Store.Actor}
end

defmodule Macus.Store.EventTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Access.Grant

  alias Macus.Store.{
    Actor,
    BearerToken,
    DockerEngine,
    Event,
    Governed,
    SetupRun
  }

  alias Macus.TestSupport.StoreFixtures
  alias __MODULE__.Table

  setup do
    root = Path.join(System.tmp_dir!(), "mev-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    StoreFixtures.start!(state, uid)
    %{state: state, uid: uid}
  end

  # Every record with a state, also one that is added later.
  defp governed do
    {:ok, modules} = :application.get_key(:macus, :modules)

    for module <- modules,
        Code.ensure_loaded?(module),
        function_exported?(module, :governors, 0),
        do: module
  end

  test "every governed record names this recorder, and the database refuses to delete it", ctx do
    assert length(governed()) >= 19

    run(ctx, fn ->
      triggers =
        for [table, sql] <-
              Repo.query!("SELECT tbl_name, sql FROM sqlite_master WHERE type = 'trigger'").rows,
            String.starts_with?(
              sql,
              "CREATE TRIGGER #{table}_no_delete BEFORE DELETE ON #{table}"
            ),
            # Without a condition.
            not String.contains?(sql, "WHEN"),
            do: table

      for schema <- governed() do
        assert [%{via: via}] = schema.governors()
        assert {schema, via.__eventful_recorder__()} == {schema, Event}
        assert {schema, schema.__schema__(:source) in triggers} == {schema, true}
      end
    end)
  end

  describe "an event" do
    test "has exactly these metadata, as JSON in the column", ctx do
      run(ctx, fn ->
        owner = Actor.owner(ctx.uid)
        engine = Repo.insert!(%DockerEngine{})

        {:ok, %Event{} = event} = Governed.created(engine, owner, "add")

        assert {event.record, event.record_id, event.actor} ==
                 {"docker_engines", engine.id, owner}

        {:ok, engine} = Governed.transition(engine, owner, "create")

        {:ok, engine} =
          Governed.transition(engine, owner, "fail", %{}, comment: "x", parameters: %{"a" => 1})

        {:ok, _} = Governed.transition(engine, owner, "retry", %{enabled: true}, comment: "")

        # To the same state.
        {:ok, grant} = Governed.transition(grant!(), owner, "narrow", %{projects: []})

        assert stored(engine) == [
                 {"add", metadata(nil, "absent")},
                 {"create", metadata("absent", "creating")},
                 {"fail",
                  %{
                    metadata("creating", "failed")
                    | "comment" => "x",
                      "parameters" => %{"a" => 1}
                  }},
                 # An empty comment is none. Another field that changes is not in the event.
                 {"retry", metadata("failed", "creating")}
               ]

        assert stored(grant) == [
                 {"narrow", %{"changes" => %{}, "comment" => nil, "parameters" => %{}}}
               ]

        assert Repo.query!("SELECT DISTINCT domain, actor_id FROM events").rows == [
                 ["transitions", owner.id]
               ]
      end)
    end

    test "has the same bytes as in a table of Eventful", ctx do
      run(ctx, fn ->
        system = Actor.system()

        Repo.query!("""
        CREATE TABLE agent_grant_events (id INTEGER PRIMARY KEY, agent_grant_id, actor_id,
          domain, name, metadata, inserted_at, updated_at)
        """)

        for {from, name, to} <- [
              {"requested", "activate", "active"},
              {"requested", "narrow", "requested"}
            ],
            comment <- [nil, "", "why"],
            # `Governed` takes nothing else.
            parameters <- [%{}, %{"a" => [1]}, %{a: %{b: nil}}] do
          Repo.query!("UPDATE agent_grants SET current_state = 'refused'")
          grant = grant!()
          assert grant.current_state == from

          params = %{
            domain: "transitions",
            name: name,
            comment: comment,
            parameters: parameters
          }

          changeset = Grant.state_changeset(grant, %{current_state: to})
          {_, table} = Table.with_metadata(changeset, system, grant, params)
          Repo.insert!(table)
          assert {:ok, _} = Grant.Event.handle(grant, system, params)

          bytes = fn table ->
            sql = "SELECT domain, name, metadata FROM #{table} ORDER BY id DESC LIMIT 1"
            Repo.query!(sql).rows
          end

          assert bytes.("events") == bytes.("agent_grant_events")
        end
      end)
    end

    test "of a creation has the comment and the parameters", ctx do
      run(ctx, fn ->
        engine = Repo.insert!(%DockerEngine{})
        opts = [comment: "why", parameters: %{"a" => 1}]
        {:ok, _} = Governed.created(engine, Actor.system(), "add", opts)

        assert stored(engine) == [
                 {"add",
                  %{metadata(nil, "absent") | "comment" => "why", "parameters" => %{"a" => 1}}}
               ]

        long = [comment: String.duplicate("x", 1_025)]

        assert Governed.created(engine, Actor.system(), "add", long) ==
                 {:error, :invalid_metadata}
      end)
    end

    test "is found by its record, not by the number alone", ctx do
      run(ctx, fn ->
        system = Actor.system()
        engine = Repo.insert!(%DockerEngine{})
        run = Repo.insert!(%SetupRun{run_id: "a", current_state: "ready"})
        assert engine.id == run.id
        {:ok, _} = Governed.created(engine, system, "engine")
        {:ok, _} = Governed.created(run, system, "run")
        {:ok, _} = Governed.transition(engine, system, "create")
        names = &Repo.all(from e in Event.of(&1), order_by: e.id, select: e.name)
        assert {names.(engine), names.(DockerEngine)} == {~w(engine create), ~w(engine create)}
        assert {names.(run), names.(SetupRun)} == {["run"], ["run"]}
        assert {names.(BearerToken), names.(%{engine | id: 9})} == {[], []}
      end)
    end

    test "cannot be changed or deleted, and its actor stays", ctx do
      run(ctx, fn ->
        {:ok, event} = Governed.created(Repo.insert!(%DockerEngine{}), Actor.system(), "add")

        for {sql, message} <- [
              {"UPDATE events SET name = 'x'", "events refuses UPDATE"},
              {"UPDATE events SET record_id = 9", "events refuses UPDATE"},
              {"DELETE FROM events", "events refuses DELETE"},
              {"INSERT INTO events (record, record_id, actor_id, domain, name, metadata, " <>
                 "inserted_at, updated_at) VALUES ('docker_engines', 1, 99, 'x', 'x', '{}', '', '')",
               "FOREIGN KEY constraint failed"}
            ],
            do: assert({:error, %Exqlite.Error{message: ^message}} = Repo.query(sql), sql)

        assert [[_, _, "actors", "actor_id", "id", _, "RESTRICT", _]] =
                 Repo.query!("PRAGMA foreign_key_list(events)").rows

        assert Repo.reload!(event).name == "add"
      end)
    end
  end

  describe "an event that cannot be written" do
    setup ctx do
      run(ctx, fn ->
        engine = Repo.insert!(%DockerEngine{})
        {:ok, _} = Governed.created(engine, Actor.system(), "add")
        %{engine: Repo.reload!(engine)}
      end)
    end

    test "leaves the state as it was", ctx do
      run(ctx, fn ->
        full!()

        assert_raise Exqlite.Error, ~r/^full/, fn ->
          Governed.transition(ctx.engine, Actor.system(), "create", %{enabled: true})
        end

        unchanged!(ctx)
        grant = grant!()

        assert_raise Exqlite.Error, ~r/^full/, fn ->
          Governed.transition(grant, Actor.system(), "narrow", %{projects: []})
        end

        assert Repo.reload!(grant) == Repo.get!(Grant, grant.id)
        assert Repo.reload!(grant).projects == ["agents"]
      end)
    end

    test "leaves no new record", ctx do
      run(ctx, fn ->
        full!()

        assert_raise Exqlite.Error, ~r/^full/, fn ->
          Macus.Store.BearerTokens.issue(ctx.uid, "ci", ["incus.read"])
        end

        assert Repo.aggregate(BearerToken, :count) == 0
      end)
    end

    test "because it has no actor is an error, and not an unknown transition", ctx do
      run(ctx, fn ->
        assert {:error, %Eventful.Error{code: :event, message: %Ecto.Changeset{errors: errors}}} =
                 Eventful.Transit.perform(ctx.engine, nil, "create")

        assert Keyword.keys(errors) == [:actor]
        unchanged!(ctx)
      end)
    end

    defp unchanged!(ctx) do
      assert Repo.reload!(ctx.engine) == ctx.engine
      assert Repo.aggregate(Event, :count) == 1
    end
  end

  test "a transition from a state that is over writes none", ctx do
    run(ctx, fn ->
      system = Actor.system()
      engine = Repo.insert!(%DockerEngine{})
      {:ok, _} = Governed.transition(engine, system, "create")
      assert Governed.transition(engine, system, "create") == {:error, :state_changed}
      assert Governed.transition(engine, system, "stop") == {:error, :invalid_transition}

      # Also one to the same state.
      grant = grant!()
      {:ok, _} = Governed.transition(grant, system, "narrow", %{projects: []})
      stale = Governed.transition(grant, system, "narrow", %{projects: ["agents", "x"]})
      assert stale == {:error, :state_changed}
      assert Repo.reload!(grant).projects == []
      assert Repo.aggregate(Event, :count) == 2
    end)
  end

  defp full!,
    do:
      Repo.query!(
        "CREATE TRIGGER full BEFORE INSERT ON events BEGIN SELECT RAISE(ABORT, 'full'); END"
      )

  defp grant! do
    Repo.insert!(%Grant{
      principal: "agent:claude",
      access: "changes",
      operations: [],
      projects: ["agents"],
      route_count: 1
    })
  end

  defp metadata(from, to) do
    %{
      "changes" => %{"current_state" => %{"from" => from, "to" => to}},
      "comment" => nil,
      "parameters" => %{}
    }
  end

  # The bytes of the column, decoded.
  defp stored(%schema{id: id}) do
    sql = "SELECT name, metadata FROM events WHERE record = ? AND record_id = ? ORDER BY id"

    for [name, metadata] <- Repo.query!(sql, [schema.__schema__(:source), id]).rows,
        do: {name, Jason.decode!(metadata)}
  end

  defp run(ctx, work), do: Store.run(ctx.state, work)
end
