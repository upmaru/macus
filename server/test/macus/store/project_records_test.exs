defmodule Macus.Store.ProjectRecordsTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.ExOS.{ProjectName, RepoAddress}

  alias Macus.Store.{
    Actor,
    AgentClients,
    AgentGrant,
    AgentGrants,
    AgentProject,
    AgentProjects,
    BearerTokens,
    Expiry,
    Governed,
    Migrations,
    Migrator,
    PolicyChange,
    PolicyChanges,
    ProjectAccess,
    ProjectAccesses,
    ProjectRequest,
    ProjectRequests,
    WorkloadRoutes
  }

  alias Macus.TestSupport.StoreFixtures

  @added 20_261_231_000_010
  @system "system:macus"
  @claude "agent:claude"
  @codex "agent:codex"
  @repository %RepoAddress{kind: :repository, address: "github.com/upmaru/macus"}
  @other %RepoAddress{kind: :repository, address: "github.com/other/macus"}
  @input %{"repository" => "upmaru/macus"}

  # Each kind with all its states and its whole graph. Everything else is refused.
  @graphs %{
    AgentProject =>
      {~w(opening active removed),
       [
         {"active", "active", "move"},
         {"active", "removed", "remove"},
         {"opening", "active", "activate"},
         {"opening", "removed", "cancel"},
         {"removed", "opening", "open"}
       ]},
    ProjectAccess =>
      {~w(granting active ended),
       [
         {"active", "ended", "end"},
         {"ended", "ended", "confirm"},
         {"granting", "active", "activate"},
         {"granting", "ended", "end"}
       ]},
    ProjectRequest =>
      {~w(waiting approved denied expired withdrawn),
       [
         {"waiting", "approved", "approve"},
         {"waiting", "denied", "deny"},
         {"waiting", "expired", "expire"},
         {"waiting", "withdrawn", "withdraw"}
       ]}
  }

  setup do
    root = Path.join(System.tmp_dir!(), "macus-records-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    %{state: state, uid: File.lstat!(root).uid}
  end

  describe "the graph of" do
    setup :store

    for {schema, {states, graph}} <- @graphs do
      test "#{inspect(schema)} is exactly the one of the design", ctx do
        schema = unquote(schema)
        states = unquote(states)
        graph = unquote(Macro.escape(graph))
        assert Governed.graph(Module.concat(schema, Transitions)) == graph
        assert [%{governs: :current_state, lock: :lock_version}] = schema.governors()

        run(ctx, fn ->
          system = Actor.system()
          events = graph |> Enum.map(&elem(&1, 2)) |> Enum.uniq()

          for from <- states, event <- events do
            record = record!(schema, from)
            before = steps(schema)

            case List.keyfind(Enum.filter(graph, &(elem(&1, 0) == from)), event, 2) do
              {_, to, _} ->
                assert {:ok, %{current_state: ^to}} = Governed.transition(record, system, event)
                assert steps(schema) == before ++ [{event, @system}]

              nil ->
                assert Governed.transition(record, system, event) == {:error, :invalid_transition}
                assert {Repo.reload!(record), steps(schema)} == {record, before}
            end
          end
        end)
      end
    end
  end

  describe "the database" do
    setup [:store, :switched, :agents]

    test "allows one waiting request for each agent and address", ctx do
      run(ctx, fn ->
        first = request!(@claude, "github.com/a/b")
        request!(@codex, "github.com/a/b")
        request!(@claude, "github.com/a/c")
        request!(@claude, "notes", "claude")
        refused!("project_requests", fn -> request!(@claude, "github.com/a/b") end)
        refused!("project_requests", fn -> request!(@claude, "notes", "claude") end)
        {:ok, _} = Governed.transition(first, Actor.system(), "deny")
        assert request!(@claude, "github.com/a/b")
      end)
    end

    test "allows one project for each name and address", ctx do
      run(ctx, fn ->
        project!(name: "own")
        project!(name: "macus", address: "github.com/upmaru/macus", current_state: "opening")

        for fields <- [
              [name: "own"],
              [name: "own", current_state: "opening"],
              [name: "macus"],
              [name: "macus", address: "github.com/other/macus"],
              [name: "own", address: "github.com/other/own"],
              [name: "x", address: "github.com/upmaru/macus"]
            ],
            do: refused!("agent_projects", fn -> project!(fields) end)

        # A folder belongs to its agent.
        project!(name: "notes", address: "notes", folder_of: "claude")
        project!(name: "codex-notes", address: "notes", folder_of: "codex")
        refused!("", fn -> project!(name: "y", address: "notes", folder_of: "codex") end)

        # Closed ones keep what they had. Only a name of the owner's own is free again.
        Repo.query!("UPDATE agent_projects SET current_state = 'removed'")
        project!(name: "own")

        for fields <- [
              [name: "macus"],
              [name: "own-2", address: "github.com/upmaru/macus"],
              [name: "macus", address: "github.com/other/macus"],
              [name: "own", address: "github.com/other/own"]
            ],
            do: refused!("agent_projects", fn -> project!(fields) end)
      end)
    end

    test "allows one access that has not ended for each agent and project", ctx do
      run(ctx, fn ->
        [a, b] = for name <- ["a", "b"], do: project!(name: name)
        first = access!(@claude, a)
        for {principal, project} <- [{@codex, a}, {@claude, b}], do: access!(principal, project)
        refused!("project_accesses", fn -> access!(@claude, a) end)
        Repo.query!("UPDATE project_accesses SET current_state = 'active'")
        refused!("project_accesses", fn -> access!(@claude, a) end)
        {:ok, _} = Governed.transition(Repo.reload!(first), Actor.system(), "end")
        assert access!(@claude, a)
      end)
    end

    test "keeps the values, the counts, the events and the records", ctx do
      run(ctx, fn ->
        project = project!(name: "a", address: "github.com/a/a")
        own = project!(name: "own")
        for schema <- [AgentProject, ProjectAccess, ProjectRequest], do: record!(schema, "ended")

        for sql <- [
              "UPDATE agent_projects SET name = 'x' WHERE id = #{own.id}",
              "UPDATE agent_projects SET address = NULL WHERE id = #{project.id}",
              "UPDATE agent_projects SET address = 'x' WHERE id = #{own.id}",
              "UPDATE agent_projects SET revision = 1 WHERE id = #{own.id}",
              "UPDATE agent_projects SET revision = 3 WHERE id = #{own.id}",
              "UPDATE agent_projects SET revision = 0 WHERE id = #{own.id}",
              "UPDATE project_accesses SET principal = 'x'",
              "UPDATE project_accesses SET agent_project_id = #{own.id}",
              "UPDATE project_requests SET principal = 'x'",
              "UPDATE project_requests SET address = 'x'",
              "UPDATE project_requests SET folder_of = 'x'",
              "UPDATE project_requests SET expires_at = '2099-01-01'",
              "UPDATE project_requests SET revision = 3",
              "DELETE FROM agent_projects",
              "DELETE FROM project_accesses",
              "DELETE FROM project_requests"
            ],
            do: assert({:error, %Exqlite.Error{}} = Repo.query(sql), sql)

        for table <- ~w(project_access_events project_request_events agent_project_events) do
          Repo.query!(
            "INSERT INTO #{table} (#{String.trim_trailing(table, "_events")}_id, actor_id, domain, " <>
              "name, metadata, inserted_at, updated_at) VALUES (1, 1, 'x', 'x', '{}', 'x', 'x')"
          )

          for sql <- ["UPDATE #{table} SET name = 'y'", "DELETE FROM #{table}"],
              do: assert({:error, %Exqlite.Error{}} = Repo.query(sql), sql)
        end
      end)
    end

    test "takes the revision of an end once, and only after the end", ctx do
      run(ctx, fn ->
        access = access!(@claude, project!(name: "a"))
        set = &Repo.query("UPDATE project_accesses SET ended_revision = #{&1}")
        assert {:error, %Exqlite.Error{}} = set.(7)
        {:ok, ended} = Governed.transition(access, Actor.system(), "end")
        assert {:ok, _} = set.(7)
        assert {:error, %Exqlite.Error{}} = set.(8)
        assert {:error, %Exqlite.Error{}} = set.("NULL")
        assert Repo.reload!(ended).ended_revision == 7
      end)
    end
  end

  describe "a project" do
    setup [:store, :switched, :agents]

    test "is opened, closed and opened again for its address, with one number", ctx do
      run(ctx, fn ->
        assert {:ok, project} = AgentProjects.open(ctx.uid, @repository, "macus", @claude)

        assert %{current_state: "opening", revision: 1, address: "github.com/upmaru/macus"} =
                 project

        # No list has it and its agent cannot use it yet.
        assert {AgentProjects.list(), ProjectAccesses.projects(@claude)} == {["agents"], []}
        assert ProjectAccesses.granting() == []
        assert {:ok, %{current_state: "active", revision: 1}} = AgentProjects.opened(project.id)

        assert {AgentProjects.list(), ProjectAccesses.projects(@claude)} ==
                 {["agents", "macus"], ["macus"]}

        assert ProjectAccesses.projects(@codex) == []
        {:ok, closed} = AgentProjects.close(ctx.uid, {project.id, 1})
        assert {closed.current_state, closed.revision} == {"removed", 2}
        assert {AgentProjects.list(), ProjectAccesses.projects(@claude)} == {["agents"], []}
        settled!(ctx)

        assert AgentProjects.open(ctx.uid, @repository, "other", @codex) == {:error, :changed}
        assert {:ok, again} = AgentProjects.open(ctx.uid, @repository, "macus", @codex)
        assert {again.id, again.current_state, again.revision} == {project.id, "opening", 3}

        assert {:ok, %{current_state: "removed", revision: 4}} =
                 AgentProjects.close(ctx.uid, {project.id, 3})

        owner = Macus.Auth.owner_key(ctx.uid)

        assert [
                 {"name", ^owner},
                 {"open", ^owner},
                 {"activate", @system},
                 {"remove", ^owner},
                 {"open", ^owner},
                 {"cancel", ^owner}
               ] = steps(AgentProject)

        assert steps(ProjectAccess) ==
                 [{"give", owner}, {"end", owner}, {"confirm", @system}] ++
                   [{"give", owner}, {"end", owner}, {"confirm", @system}]
      end)
    end

    test "never gets the name of another address, also not of a closed one", ctx do
      run(ctx, fn ->
        {:ok, project} = AgentProjects.open(ctx.uid, @repository, "macus", @claude)
        assert AgentProjects.open(ctx.uid, @repository, "macus", @codex) == {:error, :changed}
        {:ok, _} = AgentProjects.close(ctx.uid, {project.id, 1})

        for name <- ["macus", "MACUS", "agents"],
            do: assert(AgentProjects.open(ctx.uid, @other, name, @claude) == {:error, :changed})

        assert AgentProjects.given() == %{"agents" => nil, "macus" => @repository}
        assert ProjectName.choose(@other, AgentProjects.given(), []) == "other-macus"
        assert ProjectName.choose(@repository, AgentProjects.given(), []) == "macus"

        # And the owner cannot take it for a project of their own.
        {:ok, _} = WorkloadRoutes.change(ctx.uid, "direct")
        assert AgentProjects.set(ctx.uid, ["agents", "macus"]) == {:error, :name_taken}
        assert AgentProjects.list() == ["agents"]
      end)
    end

    test "can be one of 64, with those that are still made", ctx do
      run(ctx, fn ->
        for n <- 1..62, do: project!(name: "p#{n}")
        assert {:ok, _} = AgentProjects.open(ctx.uid, @repository, "macus", @claude)

        assert AgentProjects.open(ctx.uid, @other, "other-macus", @claude) ==
                 {:error, :too_many_projects}

        {:ok, _} = WorkloadRoutes.change(ctx.uid, "direct")
        names = AgentProjects.list()
        assert length(names) == 63
        assert AgentProjects.set(ctx.uid, names ++ ["new"]) == {:error, :too_many_projects}
        assert AgentProjects.list() == names
      end)
    end

    test "has a revision that counts what the owner agrees to, and nothing else", ctx do
      run(ctx, fn ->
        {:ok, %{id: id}} = AgentProjects.open(ctx.uid, @repository, "macus", @claude)
        {:ok, other} = AgentProjects.open(ctx.uid, @other, "other-macus", @codex)
        revision = fn -> Repo.get!(AgentProject, id).revision end

        same = fn fun ->
          before = revision.()
          fun.()
          assert(revision.() == before)
        end

        up = fn fun ->
          before = revision.()
          assert {:ok, %{id: ^id}} = fun.({id, before})
          assert revision.() == before + 1
        end

        assert revision.() == 1
        same.(fn -> {:ok, _} = AgentProjects.opened(id) end)
        # What exOS confirms, a new token and a new reading.
        same.(fn -> settled!(ctx) end)
        assert Enum.any?(Repo.all(ProjectAccess), &(&1.current_state == "active"))
        same.(fn -> token!(ctx, "claude", false) end)
        same.(fn -> AgentGrants.prepare!(now()) end)
        # Another project.
        same.(fn -> {:ok, _} = AgentProjects.opened(other.id) end)
        same.(fn -> {:ok, _} = AgentProjects.admit(ctx.uid, {other.id, 1}, @claude) end)
        same.(fn -> {:ok, _} = AgentProjects.close(ctx.uid, {other.id, 2}) end)

        up.(&AgentProjects.admit(ctx.uid, &1, @codex))
        up.(&AgentProjects.dismiss(ctx.uid, &1, @claude))
        up.(&AgentProjects.move(ctx.uid, &1, %{@repository | address: "github.com/new/macus"}))
        up.(&AgentProjects.close(ctx.uid, &1))
        settled!(ctx)

        up.(fn _ ->
          address = %{@repository | address: "github.com/new/macus"}
          AgentProjects.open(ctx.uid, address, "macus", @codex)
        end)

        up.(&AgentProjects.close(ctx.uid, &1))

        # The agent that the owner removes was taken out too.
        assert {:ok, project} = AgentProjects.admit(ctx.uid, {agents(), 1}, @codex)
        {:ok, _} = AgentClients.remove(ctx.uid, "codex")
        assert Repo.reload!(project).revision == project.revision + 1
      end)
    end

    test "changes only in the condition that the owner saw", ctx do
      run(ctx, fn ->
        {:ok, project} = AgentProjects.open(ctx.uid, @repository, "macus", @claude)
        {:ok, _} = AgentProjects.opened(project.id)
        {:ok, %{revision: 2}} = AgentProjects.admit(ctx.uid, {project.id, 1}, @codex)
        before = {Repo.reload!(project), steps(ProjectAccess)}

        for {seen, error} <- [
              {{project.id, 1}, :changed},
              {{project.id, 3}, :changed},
              {{99, 1}, :not_found}
            ],
            change <- [
              &AgentProjects.close(ctx.uid, &1),
              &AgentProjects.dismiss(ctx.uid, &1, @claude),
              &AgentProjects.admit(ctx.uid, &1, @claude),
              &AgentProjects.move(ctx.uid, &1, @other)
            ],
            do: assert(change.(seen) == {:error, error})

        for {change, error} <- [
              {&AgentProjects.admit(&1, &2, @codex), :has_access},
              {&AgentProjects.admit(&1, &2, "agent:unknown"), :unknown_agent},
              {&AgentProjects.admit(&1, &2, "macus:owner"), :unknown_agent},
              {&AgentProjects.dismiss(&1, &2, "agent:unknown"), :not_found},
              {&AgentProjects.move(&1, &2, @repository), :address_taken}
            ],
            do: assert(change.(ctx.uid, {project.id, 2}) == {:error, error})

        for change <- [
              &AgentProjects.close(&1, {project.id, 2}),
              &AgentProjects.admit(&1, {project.id, 2}, @codex),
              &AgentProjects.open(&1, @other, "other-macus", @codex)
            ],
            do: assert(change.(ctx.uid + 1) == {:error, :no_owner_actor})

        assert AgentProjects.move(ctx.uid, {agents(), 1}, @other) == {:error, :no_address}
        assert {Repo.reload!(project), steps(ProjectAccess)} == before

        # A closed one is not there to be changed, whatever its revision.
        {:ok, %{revision: 3}} = AgentProjects.close(ctx.uid, {project.id, 2})
        assert AgentProjects.close(ctx.uid, {project.id, 3}) == {:error, :changed}
      end)
    end

    test "of two changes at once to what the owner saw, one is made", ctx do
      {:ok, project} =
        run(ctx, fn -> AgentProjects.open(ctx.uid, @repository, "macus", @claude) end)

      results =
        at_once(ctx, [
          fn -> AgentProjects.close(ctx.uid, {project.id, 1}) end,
          fn -> AgentProjects.admit(ctx.uid, {project.id, 1}, @codex) end
        ])

      assert [{:error, :changed}, {:ok, %{revision: 2}}] = Enum.sort(results)
    end
  end

  describe "an access" do
    setup [:store, :switched, :agents]

    test "ends with the revision of the owner grants, and only then comes another", ctx do
      run(ctx, fn ->
        id = agents()
        {:ok, _} = AgentProjects.admit(ctx.uid, {id, 1}, @claude)
        settled!(ctx, 700)
        {:ok, _} = AgentProjects.dismiss(ctx.uid, {id, 2}, @claude)
        assert [%{current_state: "ended", ended_revision: nil}] = Repo.all(ProjectAccess)
        assert AgentProjects.admit(ctx.uid, {id, 3}, @claude) == {:error, :access_ending}
        # Only for this agent.
        assert {:ok, _} = AgentProjects.admit(ctx.uid, {id, 3}, @codex)
        settled!(ctx, 701)
        assert %{ended_revision: 701} = hd(Repo.all(ProjectAccess))
        assert {:ok, _} = AgentProjects.admit(ctx.uid, {id, 4}, @claude)
      end)
    end

    test "is tied to the name, also when the owner names another project so", ctx do
      run(ctx, fn ->
        {:ok, _} = AgentProjects.admit(ctx.uid, {agents(), 1}, @claude)
        settled!(ctx)
        {:ok, []} = AgentProjects.set(ctx.uid, [])
        {:ok, _} = WorkloadRoutes.change(ctx.uid, "direct")
        {:ok, ["agents"]} = AgentProjects.set(ctx.uid, ["agents"])
        id = agents()
        assert AgentProjects.admit(ctx.uid, {id, 1}, @claude) == {:error, :access_ending}
        settled!(ctx, 900)
        assert {:ok, _} = AgentProjects.admit(ctx.uid, {id, 1}, @claude)
      end)
    end

    test "that exOS never had ends at once, before the next document", ctx do
      run(ctx, fn ->
        {:ok, _} = WorkloadRoutes.change(ctx.uid, "direct")
        Repo.insert!(%PolicyChange{revision: 41, digest: "x", current_state: "refused"})
        {:ok, _} = AgentProjects.admit(ctx.uid, {agents(), 1}, @claude)
        {:ok, _} = AgentProjects.dismiss(ctx.uid, {agents(), 2}, @claude)
        assert [%{ended_revision: 42}] = Repo.all(ProjectAccess)
        assert PolicyChanges.next_revision(0) >= 42
      end)
    end

    test "ends with the agent, and one of the same name starts without a project", ctx do
      run(ctx, fn ->
        {:ok, project} = AgentProjects.admit(ctx.uid, {agents(), 1}, @claude)
        {:ok, _} = AgentProjects.admit(ctx.uid, {agents(), 2}, @codex)
        # A new token, and a second one that is given up again, take nothing away.
        first = token!(ctx, "claude", false)
        {:ok, _, second} = AgentClients.add(ctx.uid, "claude", false)
        {:ok, _} = AgentClients.remove(ctx.uid, "claude", second.bearer_token.token_id)
        assert ProjectAccesses.projects(@claude) == ["agents"]
        # Neither does a token that is over.
        {:ok, _, false} = BearerTokens.revoke(ctx.uid, first.bearer_token.token_id)
        assert ProjectAccesses.projects(@claude) == ["agents"]

        {:ok, _} = AgentClients.remove(ctx.uid, "claude")
        assert ProjectAccesses.agents() == %{@codex => ["agents"]}
        assert Repo.reload!(project).revision == 4
        settled!(ctx)
        assert AgentProjects.admit(ctx.uid, {agents(), 4}, @claude) == {:error, :unknown_agent}
        token!(ctx, "claude", false)
        assert ProjectAccesses.projects(@claude) == []
      end)
    end

    test "is needed for each project of a grant before agents move to exOS", ctx do
      run(ctx, fn ->
        {:ok, _} = WorkloadRoutes.change(ctx.uid, "direct")
        grant = %{AgentGrants.wanted(@claude, "look") | projects: ["agents"]}
        Repo.insert!(%{grant | current_state: "active"})
        assert WorkloadRoutes.change(ctx.uid, "exos") == {:error, :own_projects}
        assert WorkloadRoutes.current() == "direct"
        {:ok, _} = AgentProjects.admit(ctx.uid, {agents(), 1}, @claude)
        assert {:ok, _} = WorkloadRoutes.change(ctx.uid, "exos")
      end)
    end

    test "changes what exOS was asked for and has not confirmed", ctx do
      run(ctx, fn ->
        token!(ctx, "third", false)
        {:ok, _} = AgentProjects.admit(ctx.uid, {agents(), 1}, "agent:third")

        {:ok, {:ok, :requested}} =
          Repo.transaction(fn -> AgentGrants.agree!(ctx.uid, "agent:third") end)

        grants = fn ->
          for %{principal: "agent:third"} = grant <- AgentGrants.open(), into: %{} do
            assert grant.asked == []
            {grant.access, {grant.current_state, grant.projects}}
          end
        end

        # The reads follow. The agreement is what the owner has just been asked.
        {:ok, project} = AgentProjects.open(ctx.uid, @repository, "macus", "agent:third")
        {:ok, _} = AgentProjects.opened(project.id)

        assert grants.() == %{
                 "look" => {"requested", ["agents", "macus"]},
                 "changes" => {"requested", ["agents"]}
               }

        # With none of its projects left it is taken back.
        {:ok, _} = AgentProjects.dismiss(ctx.uid, {agents(), 2}, "agent:third")

        assert grants.() == %{
                 "look" => {"requested", ["agents", "macus"]},
                 "changes" => {"withdrawing", ["agents"]}
               }
      end)
    end
  end

  describe "a request" do
    setup [:store, :switched, :agents]

    test "is made once, with the address as it is read, and is about to open", ctx do
      run(ctx, fn ->
        now = now()
        assert {:ok, request} = ProjectRequests.ask("claude", @input, now)

        assert %{
                 principal: @claude,
                 address: "github.com/upmaru/macus",
                 folder_of: nil,
                 kind: "open",
                 agent_project_id: nil,
                 revision: 1,
                 current_state: "waiting"
               } = request

        assert DateTime.diff(request.expires_at, now) == 86_400

        for same <- ["upmaru/macus", "github.com/Upmaru/Macus.git"] do
          assert {:ok, again} = ProjectRequests.ask("claude", %{"repository" => same})
          assert again.id == request.id
        end

        assert {:ok, folder} = ProjectRequests.ask("claude", %{"folder" => "notes"})
        assert {folder.address, folder.folder_of} == {"notes", "claude"}
        assert {:ok, _} = ProjectRequests.ask("codex", @input)
        assert length(ProjectRequests.waiting()) == 3
        assert Enum.uniq(steps(ProjectRequest)) == [{"ask", @system}]
      end)
    end

    test "is not made a fourth time while three of its agent wait", ctx do
      run(ctx, fn ->
        now = now()
        assert ProjectRequests.most() == 3
        ask = fn folder, at -> ProjectRequests.ask("claude", %{"folder" => folder}, at) end
        [first | _] = for folder <- ~w(a b c), do: elem(ask.(folder, now), 1)
        assert ask.("d", now) == {:error, :too_many_requests}
        assert {:ok, %{id: id}} = ask.("a", now)
        assert id == first.id
        assert {:ok, _} = ProjectRequests.ask("codex", %{"folder" => "d"}, now)

        # Each end makes room, also that by time.
        {:ok, _} = ProjectRequests.approve(ctx.uid, first.id, 1, "a")
        assert {:ok, _} = ask.("d", now)
        assert ask.("e", DateTime.add(now, 86_399)) == {:error, :too_many_requests}
        assert {:ok, _} = ask.("e", DateTime.add(now, 86_400))
        assert Enum.map(ProjectRequests.waiting(), & &1.address) == ["e"]
      end)
    end

    test "that the owner denied is not made again for a day", ctx do
      run(ctx, fn ->
        {:ok, request} = ProjectRequests.ask("claude", @input)
        {:ok, denied} = ProjectRequests.deny(ctx.uid, request.id)
        at = &DateTime.add(denied.updated_at, &1)

        for seconds <- [0, 1, 86_399] do
          assert {:ok, %{id: id, current_state: "denied"}} =
                   ProjectRequests.ask("claude", @input, at.(seconds))

          assert id == request.id
        end

        assert steps(ProjectRequest) |> length() == 2

        # Only this address, and only for this agent. A folder is another address.
        for {name, input} <- [
              {"claude", %{"repository" => "other/macus"}},
              {"claude", %{"folder" => "macus"}},
              {"codex", @input}
            ],
            do: assert({:ok, %{current_state: "waiting"}} = ProjectRequests.ask(name, input))

        assert {:ok, %{current_state: "waiting"} = again} =
                 ProjectRequests.ask("claude", @input, at.(86_400))

        assert again.id != request.id
      end)
    end

    test "that the owner denied does not hide the project that they open then", ctx do
      run(ctx, fn ->
        {:ok, request} = ProjectRequests.ask("claude", @input)
        {:ok, _} = ProjectRequests.deny(ctx.uid, request.id)
        {:ok, project} = AgentProjects.open(ctx.uid, @repository, "macus", @claude)
        assert {:ok, %AgentProject{id: id}} = ProjectRequests.ask("claude", @input)
        assert id == project.id

        # One that expired or was withdrawn is asked again at once.
        {:ok, other} = ProjectRequests.ask("codex", %{"folder" => "f"})
        assert ProjectRequests.expire_due(other.expires_at) == 1

        assert {:ok, %{current_state: "waiting"}} =
                 ProjectRequests.ask("codex", %{"folder" => "f"})
      end)
    end

    test "of a token is answered in the state that the agent may know", ctx do
      run(ctx, fn ->
        token = token!(ctx, "claude", true).bearer_token.token_id
        request = fn -> ProjectRequests.request(token, @input) end
        assert request.() == {:ok, :waiting}
        [%{id: id}] = ProjectRequests.waiting()
        {:ok, project} = ProjectRequests.approve(ctx.uid, id, 1, "macus")
        assert request.() == {:ok, :waiting}
        {:ok, _} = AgentProjects.opened(project.id)
        assert request.() == {:ok, :waiting}
        settled!(ctx)
        assert request.() == {:ok, {:active, "macus"}}

        # Each agent waits for its own access, and for the project.
        {:ok, _} = AgentProjects.admit(ctx.uid, {project.id, 1}, @codex)
        [codex] = for c <- AgentClients.list(), c.name == "codex", do: c.bearer_token.token_id
        assert ProjectRequests.request(codex, @input) == {:ok, :waiting}
        half = project!(name: "half", address: "github.com/a/half", current_state: "opening")
        access!(@claude, half, "active")
        assert ProjectRequests.request(token, %{"repository" => "a/half"}) == {:ok, :waiting}

        # Taken out, it waits for exOS first and then asks to join again.
        {:ok, _} = AgentProjects.dismiss(ctx.uid, {project.id, 2}, @claude)
        settled!(ctx)
        assert request.() == {:ok, :waiting}
        assert [%{id: join, kind: "join"}] = ProjectRequests.waiting()
        {:ok, _} = ProjectRequests.deny(ctx.uid, join)
        assert request.() == {:ok, :denied}

        # The token decides, and is asked before the input is read.
        for {id, input} <- [
              {"none", @input},
              {token!(ctx, "look", false).bearer_token.token_id, %{}}
            ],
            do: assert(ProjectRequests.request(id, input) == {:error, :not_permitted})

        assert ProjectRequests.request(token, %{}) == {:error, :one_input}
        token!(ctx, "claude", true)
        assert request.() == {:error, :not_permitted}
      end)
    end

    test "is only for an agent that may ask for changes through exOS now", ctx do
      run(ctx, fn ->
        token!(ctx, "look", false)

        {:ok, {:ok, :active}} =
          Repo.transaction(fn -> AgentGrants.agree!(ctx.uid, "agent:late") end)

        over = [now: DateTime.add(now(), -9), expires_at: DateTime.add(now(), -5)]
        {:ok, _, _} = AgentClients.add(ctx.uid, "late", true, over)

        for name <- ["look", "late", "unknown"],
            do: assert(ProjectRequests.ask(name, @input) == {:error, :changes_not_allowed})

        {:ok, _} = WorkloadRoutes.change(ctx.uid, "direct")
        assert ProjectRequests.ask("claude", @input) == {:error, :changes_not_allowed}
        {:ok, _} = WorkloadRoutes.change(ctx.uid, "exos")
        # Its token is from before.
        assert ProjectRequests.ask("claude", @input) == {:error, :changes_not_allowed}
        assert Repo.all(ProjectRequest) == []
      end)
    end

    test "that is approved opens the project for its agent alone", ctx do
      run(ctx, fn ->
        {:ok, request} = ProjectRequests.ask("claude", @input)
        assert {:ok, project} = ProjectRequests.approve(ctx.uid, request.id, 1, "macus")
        assert {project.current_state, project.name, project.revision} == {"opening", "macus", 1}
        {:ok, _} = AgentProjects.opened(project.id)
        assert ProjectAccesses.agents() == %{@claude => ["macus"]}
        assert {:ok, %AgentProject{name: "macus"}} = ProjectRequests.ask("claude", @input)

        owner = Macus.Auth.owner_key(ctx.uid)
        assert steps(ProjectRequest) == [{"ask", @system}, {"approve", owner}]
        assert {"open", owner} in steps(AgentProject)

        # Once it is closed, the same address asks for the same project.
        {:ok, _} = AgentProjects.close(ctx.uid, {project.id, 1})
        settled!(ctx)
        assert {:ok, again} = ProjectRequests.ask("claude", @input)
        assert {again.kind, again.agent_project_id} == {"open", project.id}
        assert ProjectRequests.approve(ctx.uid, again.id, 1, "other") == {:error, :changed}

        assert {:ok, %{id: id, revision: 3}} =
                 ProjectRequests.approve(ctx.uid, again.id, 1, "macus")

        assert id == project.id
      end)
    end

    test "is about joining as soon as another agent has the project", ctx do
      run(ctx, fn ->
        {:ok, first} = ProjectRequests.ask("claude", @input)
        {:ok, second} = ProjectRequests.ask("codex", @input)
        {:ok, project} = ProjectRequests.approve(ctx.uid, first.id, 1, "macus")

        # So what the owner saw before is not what they would agree to.
        assert %{kind: "join", revision: 2, agent_project_id: id} = Repo.reload!(second)
        assert id == project.id
        assert ProjectRequests.approve(ctx.uid, second.id, 1, "macus") == {:error, :changed}
        assert ProjectRequests.approve(ctx.uid, second.id, 2, "other") == {:error, :changed}
        assert Repo.reload!(second).current_state == "waiting"

        # Each change of the project gives it another revision too.
        token!(ctx, "third", false)
        {:ok, _} = AgentProjects.opened(project.id)
        assert Repo.reload!(second).revision == 2
        {:ok, _} = AgentProjects.admit(ctx.uid, {project.id, 1}, "agent:third")
        assert Repo.reload!(second).revision == 3
        {:ok, _} = AgentProjects.dismiss(ctx.uid, {project.id, 2}, "agent:third")
        assert Repo.reload!(second).revision == 4

        assert {:ok, %{revision: 4}} = ProjectRequests.approve(ctx.uid, second.id, 4, "macus")
        assert ProjectAccesses.agents() == %{@claude => ["macus"], @codex => ["macus"]}
        # Its agreement asks exOS for it with the same answer.
        assert [["macus"]] = for(%{principal: @codex} = g <- AgentGrants.open(), do: g.asked)

        # Closed before exOS had it, and exOS may still get it.
        {:ok, _} = AgentProjects.close(ctx.uid, {project.id, 4})
        assert AgentGrants.closing() == ["macus"]
      end)
    end

    test "for a folder is not about the folder of another agent", ctx do
      run(ctx, fn ->
        {:ok, mine} = ProjectRequests.ask("claude", %{"folder" => "notes"})
        {:ok, other} = ProjectRequests.ask("codex", %{"folder" => "notes"})
        {:ok, _} = ProjectRequests.approve(ctx.uid, mine.id, 1, "notes")
        assert %{kind: "open", revision: 1, agent_project_id: nil} = Repo.reload!(other)
        assert {:ok, project} = ProjectRequests.approve(ctx.uid, other.id, 1, "codex-notes")
        assert {project.folder_of, project.name} == {"codex", "codex-notes"}
      end)
    end

    test "follows a project that closes, that moves, and one that the agent gets", ctx do
      run(ctx, fn ->
        {:ok, project} = AgentProjects.open(ctx.uid, @repository, "macus", @claude)
        {:ok, _} = AgentProjects.opened(project.id)
        {:ok, %{kind: "join"} = request} = ProjectRequests.ask("codex", @input)
        {:ok, elsewhere} = ProjectRequests.ask("codex", %{"repository" => "other/macus"})

        {:ok, _} = AgentProjects.move(ctx.uid, {project.id, 1}, @other)
        assert %{kind: "open", agent_project_id: nil, revision: 2} = Repo.reload!(request)
        assert %{kind: "join", revision: 2} = Repo.reload!(elsewhere)

        {:ok, _} = AgentProjects.close(ctx.uid, {project.id, 2})
        assert %{kind: "open", agent_project_id: id, revision: 3} = Repo.reload!(elsewhere)
        assert id == project.id
        assert Repo.reload!(request).revision == 2

        # The owner gives it without the request.
        {:ok, _} = AgentProjects.open(ctx.uid, @other, "macus", @codex)
        assert Repo.reload!(elsewhere).current_state == "withdrawn"
        assert Repo.reload!(request).current_state == "waiting"
      end)
    end

    test "gets one of two answers at once", ctx do
      for _ <- 1..5 do
        {:ok, request} =
          run(ctx, fn ->
            ProjectRequests.ask("claude", %{"folder" => "f#{System.unique_integer([:positive])}"})
          end)

        name = request.address
        approve = fn -> ProjectRequests.approve(ctx.uid, request.id, 1, name) end
        deny = fn -> ProjectRequests.deny(ctx.uid, request.id) end
        results = at_once(ctx, [approve, deny, approve, deny])
        assert [{:ok, _}] = Enum.filter(results, &match?({:ok, _}, &1))
        %{current_state: state} = run(ctx, fn -> Repo.reload!(request) end)
        assert state in ["approved", "denied"]
        assert Enum.count(results, &(&1 == {:error, {:answered, state}})) == 3

        # The project is there exactly if the owner agreed.
        assert run(ctx, fn -> Repo.exists?(from p in AgentProject, where: p.name == ^name) end) ==
                 (state == "approved")
      end

      assert run(ctx, fn -> length(steps(ProjectRequest)) end) == 10
    end

    test "that expires at the moment of the answer is not answered", ctx do
      run(ctx, fn ->
        now = now()

        for {seconds, answer} <- [{-1, :answered}, {0, :expired}, {1, :expired}],
            kind <- [:approve, :deny] do
          folder = "f#{seconds}#{kind}"
          {:ok, request} = ProjectRequests.ask("claude", %{"folder" => folder}, now)
          at = DateTime.add(request.expires_at, seconds)

          result =
            if kind == :approve,
              do: ProjectRequests.approve(ctx.uid, request.id, 1, "p#{folder}", at),
              else: ProjectRequests.deny(ctx.uid, request.id, at)

          if answer == :expired do
            assert result == {:error, :expired}
            assert Repo.reload!(request).current_state == "expired"
            assert List.last(steps(ProjectRequest)) == {"expire", @system}
            refute Repo.exists?(from p in AgentProject, where: p.name == ^"p#{folder}")

            assert ProjectRequests.deny(ctx.uid, request.id, at) ==
                     {:error, {:answered, "expired"}}
          else
            assert {:ok, _} = result
          end
        end
      end)
    end

    test "expires after a day by itself, and makes room for the next", ctx do
      run(ctx, fn ->
        now = now()
        {:ok, request} = ProjectRequests.ask("claude", @input, now)
        {:ok, other} = ProjectRequests.ask("codex", @input, now)
        due = request.expires_at
        assert ProjectRequests.expire_due(DateTime.add(due, -1)) == 0
        # The token of the next one has to live longer than a day.
        assert {:ok, next} = ProjectRequests.ask("claude", @input, due)
        assert next.id != request.id

        assert Enum.map([request, other], &Repo.reload!(&1).current_state) == [
                 "expired",
                 "expired"
               ]
      end)

      later = DateTime.add(now(), 3 * 86_400)
      assert {:ok, %{project_requests: 1}} = Expiry.run(ctx.store, later)
      assert run(ctx, &ProjectRequests.waiting/0) == []
    end

    test "ends with what lets its agent ask", ctx do
      for {name, change} <- [
            {"removed", fn _ -> {:ok, _} = AgentClients.remove(ctx.uid, "removed") end},
            {"look", fn _ -> token!(ctx, "look", false) end},
            {"revoked", fn id -> {:ok, _, _} = BearerTokens.revoke(ctx.uid, id) end}
          ] do
        run(ctx, fn ->
          client = token!(ctx, name, true)
          {:ok, request} = ProjectRequests.ask(name, @input)
          {:ok, kept} = ProjectRequests.ask("codex", @input)
          change.(client.bearer_token.token_id)
          assert Repo.reload!(request).current_state == "withdrawn"
          assert Repo.reload!(kept).current_state == "waiting"

          for answer <- [
                ProjectRequests.approve(ctx.uid, request.id, 1, "macus"),
                ProjectRequests.deny(ctx.uid, request.id)
              ],
              do: assert(answer == {:error, {:answered, "withdrawn"}})

          assert AgentProjects.of(@repository) == nil
        end)
      end

      run(ctx, fn ->
        {:ok, _} = WorkloadRoutes.change(ctx.uid, "direct")
        assert ProjectRequests.waiting() == []
      end)
    end

    test "of an agent that is removed at the moment of the answer leaves no access", ctx do
      for n <- 1..5 do
        name = "a#{n}"

        {:ok, request} =
          run(ctx, fn ->
            token!(ctx, name, true)
            ProjectRequests.ask(name, %{"folder" => "f"})
          end)

        [answer, {:ok, _}] =
          at_once(ctx, [
            fn -> ProjectRequests.approve(ctx.uid, request.id, 1, "p#{n}") end,
            fn -> AgentClients.remove(ctx.uid, name) end
          ])

        assert match?({:ok, _}, answer) or answer == {:error, {:answered, "withdrawn"}}
        assert run(ctx, fn -> ProjectAccesses.of("agent:" <> name) end) == []
      end
    end

    test "keeps waiting if the answer cannot be carried out", ctx do
      run(ctx, fn ->
        {:ok, request} = ProjectRequests.ask("claude", @input)
        assert ProjectRequests.approve(ctx.uid, request.id, 1, "agents") == {:error, :changed}

        assert ProjectRequests.approve(ctx.uid, request.id, 1, "a b") ==
                 {:error, :invalid_projects}

        assert ProjectRequests.approve(ctx.uid + 1, request.id, 1, "macus") ==
                 {:error, :no_owner_actor}

        assert ProjectRequests.approve(ctx.uid, 99, 1, "macus") == {:error, :not_found}
        for n <- 1..63, do: project!(name: "p#{n}")

        assert ProjectRequests.approve(ctx.uid, request.id, 1, "macus") ==
                 {:error, :too_many_projects}

        assert Repo.reload!(request).current_state == "waiting"
        assert steps(ProjectRequest) == [{"ask", @system}]
        assert Repo.all(ProjectAccess) == []
      end)
    end
  end

  describe "an address" do
    setup [:store, :switched, :agents]

    test "or an input with a password is in no log, error, event or printed record", ctx do
      marker = "MARKERaddress"

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          run(ctx, fn ->
            for text <- [
                  "https://me:#{marker}@github.com/a/b",
                  "me:#{marker}/a",
                  "#{marker}@h/a/b"
                ],
                input <- [%{"repository" => text}, %{"folder" => text}, text, %{text => 1}] do
              assert {:error, word} = ProjectRequests.ask("claude", input)
              assert word in [:one_input, :too_long, :link, :characters, :parts]
            end

            assert Repo.all(ProjectRequest) == []
            {:ok, request} = ProjectRequests.ask("claude", %{"repository" => "a/#{marker}"})
            errors = [ProjectRequests.approve(ctx.uid, request.id, 9, "p")]
            {:ok, project} = ProjectRequests.approve(ctx.uid, request.id, 1, "p")

            errors =
              errors ++
                [
                  AgentProjects.open(ctx.uid, AgentProjects.given()["p"], "p", @codex),
                  AgentProjects.move(ctx.uid, {project.id, 1}, AgentProjects.given()["p"]),
                  ProjectRequests.approve(ctx.uid, request.id, 1, "p")
                ]

            {:ok, _} = AgentProjects.opened(project.id)

            {:ok, project} =
              AgentProjects.move(ctx.uid, {project.id, 1}, %{
                @other
                | address: "h.example/#{marker}/a"
              })

            events =
              for table <- ~w(agent_project_events project_request_events project_access_events
                              agent_grant_events),
                  do: Repo.query!("SELECT * FROM #{table}").rows

            shown = [Enum.map(AgentGrants.open(), &AgentGrants.to_map/1), errors, events]
            shown = [Repo.reload!(request), project, AgentProjects.given() | shown]
            shown = [Repo.all(AgentGrant) | shown]
            all = inspect(shown, limit: :infinity, printable_limit: :infinity)
            refute String.downcase(all) =~ String.downcase(marker)
          end)
        end)

      refute String.downcase(log) =~ String.downcase(marker)
    end

    test "is in no crash report", ctx do
      marker = "MARKERaddress"
      Process.flag(:trap_exit, true)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          run(ctx, fn ->
            {:ok, request} = ProjectRequests.ask("claude", %{"repository" => "a/#{marker}"})
            {:ok, project} = ProjectRequests.approve(ctx.uid, request.id, 1, "p")
            address = AgentProjects.given()["p"]
            records = [Repo.reload!(request), project, address]

            # In a process that has the records, also while it writes the address again.
            for fun <- [
                  fn _ -> ProjectRequests.approve(records, records, 1, "p") end,
                  fn _ -> AgentProjects.move(ctx.uid, records, address) end,
                  fn _ -> project!(name: "q", address: project.address) end,
                  fn _ -> Repo.insert!(%{request | id: nil, current_state: "waiting"}) end
                ] do
              {:ok, pid} = Agent.start_link(fn -> records end)
              store = Repo.get_dynamic_repo()

              Agent.cast(pid, fn records ->
                Repo.put_dynamic_repo(store)
                fun.(records)
                raise "went on"
              end)

              assert_receive {:EXIT, ^pid, reason}, 2_000
              refute String.downcase(inspect(reason)) =~ String.downcase(marker)
            end
          end)
        end)

      # The reports have the records, without the address.
      for shown <- ["ProjectRequest<", "AgentProject<", "RepoAddress<"], do: assert(log =~ shown)
      refute String.downcase(log) =~ String.downcase(marker)
    end
  end

  test "a store from before keeps its projects, and no agent gets one", ctx do
    before = Enum.reject(Migrations.all(), fn {version, _} -> version >= @added end)
    store = StoreFixtures.start!(ctx.state, ctx.uid, migrations: before)
    # As the release before wrote them, with a store whose agents use exOS.
    now = "2026-12-30T00:00:00.000000Z"

    run(ctx, fn ->
      for {id, name, state} <- [
            {1, "agents", "active"},
            {2, "builds", "removed"},
            {3, "builds", "active"}
          ] do
        Repo.query!(
          "INSERT INTO agent_projects (id, name, current_state, inserted_at, updated_at) " <>
            "VALUES (?, ?, ?, ?, ?)",
          [id, name, state, now, now]
        )
      end

      for {access, operations} <- [
            {"look", ~s(["incus_instance_get","incus_instance_list","incus_instance_state_get"])},
            {"changes", ~s(["incus_instance_create"])}
          ] do
        Repo.query!(
          "INSERT INTO agent_grants (principal, access, operations, projects, route_count, " <>
            "current_state, inserted_at, updated_at) VALUES ('agent:claude', ?, ?, " <>
            "'[\"agents\",\"builds\"]', 1, 'active', ?, ?)",
          [access, operations, now, now]
        )
      end

      {:ok, _} = Repo.query("SELECT 1")
      assert {:ok, %{applied: [@added | _]}} = Migrator.migrate(%{store | migrations: nil}, now())
      assert AgentProjects.list() == ["agents", "builds"]

      assert [
               {1, "agents", "active", 1, nil},
               {2, "builds", "removed", 2, nil},
               {3, "builds", "active", 1, nil}
             ] =
               Repo.all(
                 from p in AgentProject,
                   order_by: p.id,
                   select: {p.id, p.name, p.current_state, p.revision, p.address}
               )

      assert {Repo.all(ProjectAccess), ProjectAccesses.agents()} == {[], %{}}

      # What its agents still have at exOS has to go.
      assert AgentGrants.outstanding?(@claude)
      assert Enum.map(AgentGrants.open(), & &1.asked) == [[], []]
      assert AgentGrants.wanted(@claude, "look").projects == []

      # The numbers go on, and an agent gets one as in any other store.
      {:ok, _} = AgentProjects.set(ctx.uid, ["agents", "builds", "new"])
      assert Repo.get_by!(AgentProject, name: "new").id == 4
      token!(ctx, "codex", false)
      assert {:ok, %{revision: 2}} = AgentProjects.admit(ctx.uid, {3, 1}, @codex)
      assert ProjectAccesses.agents() == %{@codex => ["builds"]}
    end)
  end

  defp store(ctx), do: %{store: StoreFixtures.start!(ctx.state, ctx.uid)}

  defp switched(ctx) do
    StoreFixtures.projects!(ctx.state, ctx.uid)
    run(ctx, fn -> {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos") end)
    :ok
  end

  # Two that may ask for changes, and have no project.
  defp agents(ctx) do
    run(ctx, fn -> for name <- ["claude", "codex"], do: token!(ctx, name, true) end)
    :ok
  end

  # The number of the project that the owner named.
  defp agents,
    do:
      Repo.one!(from p in AgentProject, where: p.name == "agents" and p.current_state == "active").id

  defp token!(ctx, name, changes) do
    if changes,
      do:
        {:ok, {:ok, :active}} =
          Repo.transaction(fn -> AgentGrants.agree!(ctx.uid, "agent:" <> name) end)

    {:ok, _token, client} = AgentClients.add(ctx.uid, name, changes)
    {:ok, _, _} = AgentClients.complete(ctx.uid, name, client.bearer_token.token_id)
    client
  end

  # As if exOS had a document of `revision` with exactly what Macus wants.
  defp settled!(_ctx, revision \\ 500) do
    {:ok, _} =
      Repo.transaction(fn ->
        AgentGrants.prepare!(now())
        scope = AgentGrants.scope()

        for grant <- AgentGrants.open() do
          case grant.current_state do
            "withdrawing" ->
              AgentGrants.move!(grant, Actor.system(), "confirm")

            "requested" ->
              AgentGrants.move!(grant, Actor.system(), "activate")

            "active" ->
              with grant = AgentGrants.narrow!(grant, scope),
                do: AgentGrants.got!(grant, grant.asked)
          end
        end

        for access <- ProjectAccesses.granting(), do: ProjectAccesses.confirm!(access)
        AgentGrants.confirm_ended!(revision)
      end)
  end

  defp record!(schema, state)

  defp record!(AgentProject, state),
    do:
      project!(
        name: "p#{System.unique_integer([:positive])}",
        address: "h/#{System.unique_integer()}",
        current_state: known(state, "active")
      )

  defp record!(ProjectAccess, state) do
    project = project!(name: "p#{System.unique_integer([:positive])}")
    Repo.reload!(access!(@claude, project, state))
  end

  defp record!(ProjectRequest, state) do
    address = "github.com/a/#{System.unique_integer([:positive])}"
    Repo.reload!(request!(@claude, address, nil, known(state, "waiting")))
  end

  defp known("ended", other), do: other
  defp known(state, _other), do: state

  defp project!(fields), do: Repo.reload!(Repo.insert!(struct!(AgentProject, fields)))

  defp access!(principal, project, state \\ "granting"),
    do:
      Repo.insert!(%ProjectAccess{
        principal: principal,
        agent_project_id: project.id,
        current_state: state
      })

  defp request!(principal, address, folder_of \\ nil, state \\ "waiting") do
    Repo.insert!(%ProjectRequest{
      principal: principal,
      address: address,
      folder_of: folder_of,
      kind: "open",
      expires_at: DateTime.add(now(), 60),
      current_state: state
    })
  end

  # By an index or a trigger of `table`.
  defp refused!(table, fun) do
    fun.()
    flunk("#{table} took it")
  rescue
    error in [Ecto.ConstraintError, Exqlite.Error] -> assert Exception.message(error) =~ table
  end

  defp steps(schema) do
    Repo.all(
      from e in Module.concat(schema, Event),
        join: a in assoc(e, :actor),
        order_by: e.id,
        select: {e.name, a.key}
    )
  end

  defp at_once(ctx, funs) do
    parent = self()

    tasks =
      for fun <- funs do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :go -> run(ctx, fun)
          end
        end)
      end

    for %Task{pid: pid} <- tasks, do: assert_receive({:ready, ^pid})
    for %Task{pid: pid} <- tasks, do: send(pid, :go)
    Task.await_many(tasks, 10_000)
  end

  defp now, do: DateTime.utc_now()
  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
