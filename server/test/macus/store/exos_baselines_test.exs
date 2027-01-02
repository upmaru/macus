defmodule Macus.Store.ExOSBaselinesTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Access.{Grant, Grants, Image, ImageVersion, Projects}

  alias Macus.Store.{
    Actor,
    Event,
    ExOSBaseline,
    ExOSBaselines,
    Governed,
    Migrations,
    Migrator,
    OwnerGrant,
    WorkloadRoutes
  }

  alias Macus.TestSupport.StoreFixtures

  @gib 1_073_741_824
  @host %{host: "vz", target: "vz-1", gateway: "macus"}
  @vm %{cpus: 4, memory_bytes: 4 * @gib, disk_bytes: 32 * @gib}
  @system "system:macus"
  @added 20_261_231_000_001

  setup do
    root = Path.join(System.tmp_dir!(), "macus-baselines-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    %{state: state, uid: File.lstat!(root).uid}
  end

  describe "the document" do
    setup :store

    test "has no project, one or several, as the store has them", ctx do
      run(ctx, fn ->
        for names <- [[], ["agents"], ["builds", "agents", "tests"]] do
          {:ok, _} = Projects.set(ctx.uid, names)
          document = next!() |> document()

          for entry <- document["grants"] ++ document["approvers"],
              do: assert(entry["namespaces"] == Enum.sort(names))
        end
      end)
    end

    test "has the versions of images that agents may still use", ctx do
      run(ctx, fn ->
        assert listed(next!()) == []
        debian = image!("debian/13")
        old = version!(debian, "c")
        # Nothing is allowed before every project has the version.
        assert listed(next!()) == []

        old = move!(old, "take")
        assert listed(next!()) == [print("c")]

        old = move!(old, "replace")
        debian |> version!("a") |> move!("take")
        # Two names of one version are one entry.
        "debian/trixie" |> image!() |> version!("a") |> move!("take")
        "alpine/3.23" |> image!() |> version!("b") |> move!("fail")
        assert listed(next!()) == [print("a"), print("c")]

        # Taking the name away does not take the version out before exOS confirmed it.
        {:ok, _} = Governed.transition(debian, Actor.owner(ctx.uid), "remove")
        assert listed(next!()) == [print("a"), print("c")]
        move!(old, "drop")
        assert listed(next!()) == [print("a")]
      end)
    end

    test "is the same for records that were made in another order", ctx do
      names = ["agents", "builds", "tests"]

      bytes =
        for {order, prints} <- [{names, ~w(a b c)}, {Enum.reverse(names), ~w(c a b)}] do
          run(ctx, fn ->
            {:error, document} =
              Repo.transaction(fn ->
                {:ok, _} = Projects.set(ctx.uid, order)
                for p <- prints, do: "image/#{p}" |> image!() |> version!(p) |> move!("take")
                Repo.rollback(next!(7_000_000_000).bytes)
              end)

            document
          end)
        end

      assert [same, same] = bytes
      assert %{"revision" => 7_000_000_001} = Jason.decode!(same)
    end
  end

  describe "the revision" do
    setup :store

    test "of a new store is at least the present time", ctx do
      run(ctx, fn ->
        assert ExOSBaselines.last() == nil
        before = System.os_time(:second)
        %{baseline: baseline, bytes: bytes} = next!()
        assert baseline.revision in before..System.os_time(:second)
        assert Jason.decode!(bytes)["revision"] == baseline.revision
        assert baseline.digest == digest(bytes)
        assert ExOSBaselines.last() == Repo.get!(ExOSBaseline, baseline.id)
        assert events() == [{baseline.revision, "send", @system}]
      end)
    end

    test "stays while the content is the same, in every state that counts", ctx do
      run(ctx, fn ->
        first = next!()

        for event <- [nil, "store", "activate"] do
          if event, do: move!(ExOSBaselines.last(), event)
          before = everything()
          again = next!(first.baseline.revision)
          assert {again.bytes, again.baseline.id} == {first.bytes, first.baseline.id}
          assert next!(nil).bytes == first.bytes
          assert everything() == before
        end
      end)
    end

    test "rises with the content, also after the clock went back", ctx do
      run(ctx, fn ->
        # As if this Mac's clock had been far ahead when this one was made.
        future = System.os_time(:second) + 1_000_000
        assert %{baseline: %{revision: first}} = next!(future)
        assert first == future + 1

        {:ok, _} = Projects.set(ctx.uid, ["agents"])
        assert %{baseline: %{revision: second}} = next!()
        assert second == first + 1

        assert %{baseline: %{revision: third}} = next!(first, %{@vm | cpus: 2})
        assert third == second + 1

        other = %{@host | host: "other"}
        assert {:ok, %{baseline: %{revision: fourth}}} = ExOSBaselines.next(other, @vm, nil)
        assert fourth == third + 1

        assert events() == [
                 {first, "send", @system},
                 {first, "supersede", @system},
                 {second, "send", @system},
                 {second, "supersede", @system},
                 {third, "send", @system},
                 {third, "supersede", @system},
                 {fourth, "send", @system}
               ]
      end)
    end

    test "goes above a higher one that exOS reports, with the same content", ctx do
      run(ctx, fn ->
        first = next!()
        highest = first.baseline.revision + 5_000_000
        second = next!(highest)
        assert second.baseline.revision == highest + 1
        assert Repo.get!(ExOSBaseline, first.baseline.id).current_state == "superseded"

        assert Map.delete(document(second), "revision") ==
                 Map.delete(document(first), "revision")

        # What exOS reported before stays below.
        assert next!(highest).baseline.id == second.baseline.id
      end)
    end

    test "is a new one after a refusal", ctx do
      run(ctx, fn ->
        first = next!()
        move!(first.baseline, "refuse")
        assert ExOSBaselines.last() == nil
        second = next!(first.baseline.revision)
        assert second.baseline.revision > first.baseline.revision
        assert Repo.get!(ExOSBaseline, first.baseline.id).current_state == "refused"
      end)
    end

    test "an answer that is no revision, or a value that exOS refuses, changes nothing", ctx do
      run(ctx, fn ->
        next!()
        {:ok, _} = Projects.set(ctx.uid, ["agents"])
        before = everything()

        for highest <- [-1, 1.5, "7", 9_007_199_254_740_991],
            do: assert(ExOSBaselines.next(@host, @vm, highest) == {:error, :no_report})

        assert ExOSBaselines.next(@host, %{@vm | cpus: 0}) == {:error, "policy_malformed"}
        assert ExOSBaselines.next(%{@host | target: ""}, @vm) == {:error, "policy_malformed"}
        assert everything() == before
      end)
    end
  end

  @graphs %{
    ExOSBaseline => {
      ~w(sent stored active refused superseded),
      ~w(send store activate refuse supersede resize),
      %{
        {"sent", "store"} => "stored",
        {"sent", "refuse"} => "refused",
        {"sent", "supersede"} => "superseded",
        {"stored", "activate"} => "active",
        {"stored", "refuse"} => "refused",
        {"stored", "supersede"} => "superseded",
        {"active", "supersede"} => "superseded",
        {"sent", "resize"} => "sent",
        {"stored", "resize"} => "stored",
        {"active", "resize"} => "active",
        {"refused", "resize"} => "refused"
      }
    },
    Image => {~w(active removed), ~w(add remove), %{{"active", "remove"} => "removed"}},
    ImageVersion => {
      ~w(copying current previous dropped failed),
      ~w(copy take fail list replace drop),
      %{
        {"copying", "take"} => "current",
        {"copying", "fail"} => "failed",
        {"current", "list"} => "current",
        {"current", "replace"} => "previous",
        {"previous", "drop"} => "dropped"
      }
    },
    OwnerGrant => {
      ~w(sent active refused unanswered superseded replaced),
      ~w(send see activate refuse lose supersede replace),
      %{
        {"sent", "activate"} => "active",
        {"sent", "refuse"} => "refused",
        {"sent", "lose"} => "unanswered",
        {"unanswered", "activate"} => "active",
        {"unanswered", "supersede"} => "superseded",
        {"active", "replace"} => "replaced",
        {"replaced", "activate"} => "active",
        {"refused", "activate"} => "active",
        {"superseded", "activate"} => "active"
      }
    }
  }

  describe "the records" do
    setup :store

    test "have exactly these graphs" do
      for {schema, {_, _, allowed}} <- @graphs do
        expected = for {{from, event}, to} <- allowed, do: {from, to, event}
        assert Governed.graph(Module.concat(schema, Transitions)) == Enum.sort(expected)
        assert [%{governs: :current_state, lock: :lock_version}] = schema.governors()
      end
    end

    for {schema, {states, names, allowed}} <- @graphs, from <- states, event <- names do
      name = schema |> Module.split() |> List.last()
      to = allowed[{from, event}]
      title = if to, do: "moves #{from} to #{to}", else: "is refused from #{from}"

      test "#{name}: #{event} #{title}", ctx do
        {schema, event, to} = {unquote(schema), unquote(event), unquote(to)}

        run(ctx, fn ->
          record = record!(schema, unquote(from))
          owner = Actor.owner(ctx.uid)

          if to do
            assert {:ok, changed} = Governed.transition(record, owner, event)
            assert {changed.current_state, changed.lock_version} == {to, 1}
            assert Repo.get!(schema, record.id).current_state == to
            assert steps(schema) == [{event, owner.key}]

            # Also if the state is the same, this is not the record any more.
            assert {:error, :state_changed} = Governed.transition(record, owner, event)
          else
            assert Governed.transition(record, owner, event) == {:error, :invalid_transition}
            assert Repo.get!(schema, record.id) == record
          end

          assert length(steps(schema)) == if(to, do: 1, else: 0)
        end)
      end
    end

    test "a grant that exOS has or may get keeps its state when it gets more", ctx do
      run(ctx, fn ->
        {:ok, _} = Projects.set(ctx.uid, ["agents"])
        {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos")
        owner = Actor.owner(ctx.uid)
        assert %{images: []} = wanted = Grants.wanted("agent:claude", "changes")

        for state <- ~w(requested active refused unanswered withdrawing withdrawn) do
          grant = Repo.insert!(%{wanted | principal: "agent:#{state}", current_state: state})
          answer = Governed.transition(grant, owner, "widen", %{images: ["debian/13"]})

          if state in ["requested", "active"] do
            assert {:ok, %{current_state: ^state, images: ["debian/13"]}} = answer
            assert Repo.get!(Grant, grant.id).images == ["debian/13"]
          else
            assert answer == {:error, :invalid_transition}
            assert Repo.get!(Grant, grant.id).images == []
          end
        end

        assert steps(Grant) == [{"widen", owner.key}, {"widen", owner.key}]
      end)
    end

    test "keep their values, their events and one that counts", ctx do
      run(ctx, fn ->
        %{baseline: baseline} = next!()
        image = image!("debian/13")
        image |> version!("a") |> move!("take")
        other = image!("debian/12")
        Store.OwnerGrants.create!(1, "sha256:x", ["agents"])
        Store.OwnerGrants.seen!(1, "sha256:x", %{})

        for sql <- [
              "UPDATE exos_baselines SET revision = 9",
              "UPDATE exos_baselines SET digest = 'x'",
              "UPDATE exos_baselines SET projects = '[]'",
              "UPDATE exos_baselines SET limits = '{}'",
              "UPDATE owner_grants SET approvers = '[]'",
              "UPDATE owner_grants SET from_macus = 0",
              "UPDATE owner_grants SET revision = 9",
              "UPDATE owner_grants SET digest = 'x'",
              "UPDATE events SET name = 'x'",
              "DELETE FROM events",
              "DELETE FROM owner_grants",
              "UPDATE agent_images SET name = 'x'",
              "UPDATE agent_image_versions SET fingerprint = 'x'",
              "UPDATE agent_image_versions SET agent_image_id = #{other.id}",
              "UPDATE agent_image_versions SET released_at = '2099-01-01'",
              "DELETE FROM exos_baselines",
              "DELETE FROM agent_images",
              "DELETE FROM agent_image_versions"
            ],
            do: assert({:error, %Exqlite.Error{}} = Repo.query(sql), sql)

        # Not even a record that no event refers to can go.
        for schema <- [ExOSBaseline, ImageVersion, OwnerGrant] do
          bare = record!(schema, List.last(elem(@graphs[schema], 0)))

          assert_raise Exqlite.Error, ~r/refuses DELETE/, fn -> Repo.delete(bare) end
        end

        # A second one of each that the index refuses.
        for {record, constraint} <- [
              {%ExOSBaseline{revision: 9, digest: "x"}, "exos_baselines_one"},
              {%ExOSBaseline{
                 revision: baseline.revision,
                 digest: "x",
                 current_state: "refused"
               }, "revision"},
              {%OwnerGrant{revision: 2, from_macus: false, current_state: "active"},
               "current_state"},
              {%Image{name: "debian/13"}, "name"},
              {version(image, "a"), "fingerprint"},
              {%{version(image, "b") | current_state: "current"}, "agent_image_id"}
            ] do
          error = assert_raise Ecto.ConstraintError, fn -> Repo.insert!(record) end
          assert error.message =~ constraint
        end

        # What is over can come again.
        {:ok, _} = Governed.transition(image, Actor.owner(ctx.uid), "remove")
        again = image!("debian/13")
        for _ <- 1..2, do: again |> version!("a") |> move!("fail")
        again |> version!("a") |> move!("take")
      end)
    end

    test "have no name of a host, and their events none of a project", ctx do
      run(ctx, fn ->
        {:ok, _} = Projects.set(ctx.uid, ["MARK-project"])
        {:ok, _} = ExOSBaselines.next(%{@host | host: "MARK-host"}, @vm)
        text = &inspect(rows(&1), limit: :infinity, printable_limit: :infinity)
        # A closed project may have to stay in the baseline, so the record knows it.
        assert text.("exos_baselines") =~ "MARK-project"
        refute text.("exos_baselines") =~ "MARK-host"
        refute text.("events WHERE record = 'exos_baselines'") =~ "MARK"
      end)
    end
  end

  test "a store from before keeps its agreements, which name no image", ctx do
    before = Enum.reject(Migrations.all(), fn {version, _} -> version >= @added end)
    store = StoreFixtures.start!(ctx.state, ctx.uid, migrations: before)

    run(ctx, fn ->
      Repo.query!(
        "INSERT INTO agent_grants (principal, access, operations, projects, route_count, " <>
          "current_state, inserted_at, updated_at) VALUES ('agent:claude', 'changes', " <>
          "'[\"incus_instance_create\"]', '[\"agents\"]', 1, 'active', " <>
          "'2026-12-30T00:00:00.000000Z', '2026-12-30T00:00:00.000000Z')"
      )

      assert {:ok, %{applied: applied}} =
               Migrator.migrate(%{store | migrations: nil}, DateTime.utc_now())

      assert @added in applied

      assert [%{principal: "agent:claude", projects: ["agents"], images: []} = grant] =
               Grants.open()

      assert grant.current_state == "active"
      assert %{baseline: %{current_state: "sent"}} = next!()
    end)
  end

  test "a store from before keeps the document that exOS has, with no entry of Macus", ctx do
    added = 20_261_231_000_020
    before = Enum.reject(Migrations.all(), fn {version, _} -> version >= added end)
    store = StoreFixtures.start!(ctx.state, ctx.uid, migrations: before)

    run(ctx, fn ->
      Repo.query!(
        "INSERT INTO policy_changes (revision, digest, current_state, inserted_at, updated_at) " <>
          "VALUES (7, 'sha256:x', 'activated', " <>
          "'2026-12-30T00:00:00.000000Z', '2026-12-30T00:00:00.000000Z')"
      )

      assert {:ok, %{applied: applied}} =
               Migrator.migrate(%{store | migrations: nil}, DateTime.utc_now())

      assert added in applied
      assert [%{revision: 7, digest: "sha256:x", approvers: []}] = Repo.all(OwnerGrant)
      assert Store.OwnerGrants.approvers(7, "sha256:x") == []
      # Macus has to look before a baseline can get shorter.
      assert Store.OwnerGrants.active() == nil
      refute ExOSBaselines.shorter?()
    end)
  end

  describe "what the owner no longer wants" do
    setup :store

    test "counts first at the 256 namespaces that a baseline can have", ctx do
      names = for n <- 100..355, do: "p#{n}"

      run(ctx, fn ->
        # More than a store can have at once, over time.
        baseline = &%ExOSBaseline{revision: &1, digest: "x#{&1}", projects: &2}
        Repo.insert!(%{baseline.(1, names) | current_state: "active"})
        used = Map.new(names, &{&1, []})
        Store.OwnerGrants.create!(7, "sha256:x") |> Store.OwnerGrants.answer!("refuse", "x")
        Store.OwnerGrants.seen!(7, "sha256:x", %{"projects" => used})
        {:ok, _} = Projects.set(ctx.uid, ["new", "p100"])
        assert projects(next!()) == names

        # One entry less gives the new one its place.
        Store.OwnerGrants.seen!(8, "sha256:y", %{"projects" => Map.delete(used, "p200")})
        assert projects(next!()) == Enum.sort(["new" | names -- ["p200"]])
      end)
    end

    test "stays from before a refused baseline, and not from before that", ctx do
      run(ctx, fn ->
        for {revision, name, state} <- [
              {1, "older", "superseded"},
              {2, "before", "superseded"},
              {3, "refused", "refused"}
            ],
            do:
              Repo.insert!(%ExOSBaseline{
                revision: revision,
                digest: "x#{revision}",
                projects: [name],
                current_state: state
              })

        Store.OwnerGrants.create!(7, "sha256:x")
        assert projects(next!()) == ["before", "refused"]
      end)
    end

    test "stays with the highest limit that is named, and never above the earlier one", ctx do
      small = %{@vm | cpus: 2}

      run(ctx, fn ->
        next!()
        Store.OwnerGrants.create!(7, "sha256:x") |> Store.OwnerGrants.answer!("refuse", "x")

        for {named, cpu} <- [{3, 3}, {64, 3}, {1, 2}, {nil, 2}] do
          names = if named, do: %{"limits" => %{"cpu" => %{"most" => named}}}, else: %{}
          Store.OwnerGrants.seen!(7, "sha256:#{named}", names)
          assert {named, cpu(next!(nil, small))} == {named, cpu}
        end
      end)
    end
  end

  describe "what the owner has beyond the baseline" do
    setup :store

    # The entries of the owner in `names`. Entries of Macus have no name there.
    test "is each project, image and limit that it lacks, and stops when it is gone", ctx do
      limit = &%{"most" => &1, "others" => &2, "entries" => &3}

      run(ctx, fn ->
        assert ExOSBaselines.outside() == []
        seen!(1, %{"projects" => %{"closed" => ["grants/mine"]}})
        # Without a baseline of Macus there is nothing to compare with.
        assert ExOSBaselines.outside() == []

        {:ok, _} = Projects.set(ctx.uid, ["agents"])
        "debian/13" |> image!() |> version!("a") |> move!("take")
        next = next!()
        most = Enum.at(document(next)["grants"], 1)["limits"]

        seen!(2, %{
          "projects" => %{
            "agents" => ["grants/mine"],
            "closed" => ["grants/mine", "approvers/1"],
            "gone" => []
          },
          "images" => %{
            print("a") => ["grants/mine"],
            print("b") => ["grants/mine"],
            print("c") => []
          },
          "limits" => %{
            # Only an entry of Macus is higher.
            "cpu" => limit.(64, most["cpu"], ["grants/mine"]),
            "memory_bytes" => limit.(most["memory_bytes"], 0, []),
            "disk_bytes" =>
              limit.(most["disk_bytes"] + 1, most["disk_bytes"] + 1, ["grants/big"]),
            "processes" => limit.(1, 1, ["grants/mine"])
          }
        })

        assert ExOSBaselines.outside() == [
                 %{kind: "project", value: "closed", entries: ["grants/mine", "approvers/1"]},
                 %{kind: "image", value: print("b"), entries: ["grants/mine"]},
                 %{kind: "limit", value: "disk_bytes", entries: ["grants/big"]},
                 %{kind: "limit", value: "processes", entries: ["grants/mine"]}
               ]

        # It changes nothing in the baseline.
        assert next!().bytes == next.bytes
        seen!(3, %{"projects" => %{"agents" => ["grants/mine"]}})
        assert ExOSBaselines.outside() == []
        # Nor is it there without any document.
        Store.OwnerGrants.seen!(0, nil, %{})
        assert ExOSBaselines.outside() == []
      end)
    end

    defp seen!(revision, names),
      do: Store.OwnerGrants.seen!(revision, "sha256:#{revision}", names)
  end

  defp projects(next), do: hd(document(next)["grants"])["namespaces"]
  defp cpu(next), do: Enum.at(document(next)["grants"], 1)["limits"]["cpu"]

  defp store(ctx) do
    StoreFixtures.start!(ctx.state, ctx.uid)
    :ok
  end

  defp next!(highest \\ nil, vm \\ @vm) do
    assert {:ok, next} = ExOSBaselines.next(@host, vm, highest)
    next
  end

  defp document(%{bytes: bytes}), do: Jason.decode!(bytes)

  defp listed(next) do
    assert [%{"id" => "reads"} = reads, %{"id" => "creates", "images" => images}] =
             document(next)["grants"]

    refute Map.has_key?(reads, "images")
    images
  end

  defp print(letter), do: String.duplicate(letter, 64)

  defp digest(bytes),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp image!(name), do: created!(%Image{name: name}, "add")
  defp version!(image, letter), do: image |> version(letter) |> created!("copy")

  defp version(image, letter) do
    %ImageVersion{
      agent_image_id: image.id,
      fingerprint: print(letter),
      released_at: ~U[2026-12-29 05:24:00.000000Z]
    }
  end

  defp created!(record, event) do
    record = Repo.insert!(record)

    {:ok, _} =
      Governed.created(record, Actor.system(), event)

    record
  end

  defp move!(record, event) do
    {:ok, record} = Governed.transition(record, Actor.system(), event)
    record
  end

  defp record!(ExOSBaseline, state),
    do: stored!(%ExOSBaseline{revision: 7, digest: "sha256:x", current_state: state})

  defp record!(OwnerGrant, state) do
    stored!(%OwnerGrant{
      revision: 7,
      digest: "sha256:x",
      from_macus: true,
      current_state: state
    })
  end

  defp record!(Image, state),
    do: stored!(%Image{name: "debian/13", current_state: state})

  defp record!(ImageVersion, state) do
    image = Repo.insert!(%Image{name: "fixture/1"})
    stored!(%{version(image, "a") | current_state: state})
  end

  defp stored!(%schema{} = record), do: Repo.get!(schema, Repo.insert!(record).id)

  defp events do
    Repo.all(
      from e in Event.of(ExOSBaseline),
        join: b in ExOSBaseline,
        on: b.id == e.record_id,
        join: a in assoc(e, :actor),
        order_by: e.id,
        select: {b.revision, e.name, a.key}
    )
  end

  defp steps(schema) do
    Repo.all(
      from e in Event.of(schema),
        join: a in assoc(e, :actor),
        order_by: e.id,
        select: {e.name, a.key}
    )
  end

  defp everything,
    do: for(t <- ["exos_baselines", "events WHERE record = 'exos_baselines'"], do: rows(t))

  defp rows(table), do: Repo.query!("SELECT * FROM #{table} ORDER BY id").rows
  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
