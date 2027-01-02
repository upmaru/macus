defmodule Macus.Store.ExOSAccessTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Access.Projects

  alias Macus.Store.{
    Actor,
    Event,
    ExOSAccess,
    ExOSCertificate,
    ExOSReplacement,
    Governed,
    Migrations,
    Migrator,
    ProjectList
  }

  alias Macus.TestSupport.StoreFixtures

  @first "9f2c61d04b7e8a35c1d2e3f405162738"
  @second "00112233445566778899aabbccddeeff"
  @not_after 2_113_862_400_000
  @system "system:macus"

  setup context do
    root = Path.join(System.tmp_dir!(), "macus-exos-access-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    StoreFixtures.start!(state, uid, Map.get(context, :store, []))
    ctx = %{state: state, uid: uid, owner: Macus.Auth.owner_key(uid)}
    if context[:store] == nil, do: StoreFixtures.projects!(state, uid)
    ctx
  end

  describe "lists" do
    test "a list is stored before it is sent, and confirmed by the report", ctx do
      run(ctx, fn ->
        assert ExOSAccess.list() == nil

        assert {:ok, %{list: list, in_force: false}} = ExOSAccess.next(waiting())

        assert %{revision: 1, generation: 1, projects: ["agents"], revoked: []} = list
        assert list.current_state == "sent"
        assert events(ProjectList) == [{1, "send", @system}]

        # A lost answer: nothing is confirmed, and it is the same list.
        assert next!(waiting()) == %{list: list, in_force: false}

        # Accepted and in force are different things.
        assert next!(waiting(%{"revision" => 1})) == %{list: list, in_force: false}

        assert %{list: confirmed, in_force: true} = next!(ready(1))
        assert {confirmed.id, confirmed.current_state} == {list.id, "confirmed"}
        assert events(ProjectList) == [{1, "send", @system}, {1, "confirm", @system}]
      end)
    end

    test "a refusal of the VM is an answer too", ctx do
      run(ctx, fn ->
        next!(waiting())
        report = Map.merge(ready(1), %{"state" => "refused", "reason" => "listener_conflict"})
        assert %{list: %{current_state: "confirmed"}, in_force: true} = next!(report)
      end)
    end

    test "a start of the VM makes no record", ctx do
      run(ctx, fn ->
        next!(waiting())
        next!(ready(1))
        before = everything()

        for start <- [@second, @first, @second] do
          report = waiting(%{"start" => start, "revision" => 1, "generation" => 1})

          assert %{list: %{revision: 1, current_state: "confirmed"}, in_force: false} =
                   next!(report)

          assert %{list: %{revision: 1}, in_force: true} =
                   next!(Map.put(ready(1), "start", start))
        end

        assert everything() == before
      end)
    end

    test "the number rises with the projects, and only then", ctx do
      run(ctx, fn ->
        next!(waiting())
        next!(ready(1))

        {:ok, _} = Projects.set(ctx.uid, ["builds", "agents"])
        assert %{list: list, in_force: false} = next!(ready(1))
        assert %{revision: 2, generation: 1, projects: ["agents", "builds"]} = list

        # The same projects again, named in another order.
        {:ok, _} = Projects.set(ctx.uid, ["agents", "builds"])
        assert %{list: %{revision: 2}} = next!(ready(1))

        # The next change comes before the VM has confirmed this one.
        {:ok, _} = Projects.set(ctx.uid, ["builds"])
        assert %{list: %{revision: 3, projects: ["builds"]}} = next!(ready(1))
        assert %{in_force: true} = next!(ready(3))

        assert events(ProjectList) == [
                 {1, "send", @system},
                 {1, "confirm", @system},
                 {1, "supersede", @system},
                 {2, "send", @system},
                 {2, "supersede", @system},
                 {3, "send", @system},
                 {3, "confirm", @system}
               ]
      end)
    end

    test "a new store goes on above the numbers of the VM and replaces nothing", ctx do
      run(ctx, fn ->
        report =
          waiting(%{"revision" => 41, "generation" => 5, "certificate" => certificate("a", 5)})

        assert %{list: list, in_force: false} = next!(report)
        assert %{revision: 42, generation: 5, revoked: []} = list

        # An older store learns of a higher number later.
        assert %{list: %{revision: 42}, in_force: true} = next!(ready(42, "a", 5))
        assert %{list: %{revision: 51, generation: 5}} = next!(ready(50, "a", 5))

        # After a reset the VM has no numbers, and the list keeps its own.
        assert %{list: %{revision: 51, generation: 5}} = next!(waiting())
      end)
    end

    test "a correction in Incus is recorded once, with its time and kind", ctx do
      run(ctx, fn ->
        next!(waiting())
        next!(ready(1))

        corrected =
          Map.put(ready(1), "corrected", %{"at" => 1_800_000_000_123, "kind" => "projects"})

        for _ <- 1..3 do
          assert %{list: %{current_state: "confirmed"} = list} = next!(corrected)
          assert list.corrected_at == ~U[2027-01-15 08:00:00.123000Z]
        end

        assert [_send, _confirm, {1, "alter", @system}, {1, "confirm", @system}] =
                 events(ProjectList)

        assert %{"kind" => "projects", "corrected_at" => "2027-01-15T08:00:00.123000Z"} =
                 parameters("alter")

        # While the VM waits for the list again, a correction is not one of this list.
        before = everything()
        other = %{"at" => 1_800_000_000_999, "kind" => "name"}
        next!(waiting(%{"revision" => 1, "corrected" => other}))
        assert everything() == before

        # The next list does not get the correction of the earlier one.
        {:ok, _} = Projects.set(ctx.uid, ["builds"])
        next!(corrected)
        in_force = %{corrected | "revision" => 2}
        assert %{list: %{revision: 2, corrected_at: nil}} = next!(in_force)

        # A later one is a new one. Its kind is one of the known words.
        later = put_in(in_force["corrected"], %{"at" => 1_800_000_000_124, "kind" => "MARK"})
        next!(later)
        assert parameters("alter")["kind"] == "other"
      end)
    end

    test "a list stays altered until the VM is ready with it again", ctx do
      run(ctx, fn ->
        next!(waiting())
        next!(ready(1))

        refused =
          Map.merge(ready(1), %{
            "state" => "refused",
            "reason" => "incus_unavailable",
            "corrected" => %{"at" => 1_800_000_000_000, "kind" => "name"}
          })

        assert %{list: %{current_state: "altered"}} = next!(refused)
        assert %{list: %{current_state: "altered"}} = next!(refused)
        assert %{list: %{current_state: "altered"}} = next!(waiting(%{"revision" => 1}))
        assert %{list: %{current_state: "altered"}} = next!(Map.delete(ready(1), "revision"))
        assert %{list: %{current_state: "confirmed"}} = next!(%{refused | "state" => "ready"})

        # The owner can close a project meanwhile.
        next!(put_in(refused["corrected"]["at"], 1_800_000_000_001))
        assert ExOSAccess.list().current_state == "altered"
        {:ok, _} = Projects.set(ctx.uid, ["builds"])
        assert %{list: %{revision: 2, current_state: "sent"}} = next!(ready(1))
        assert {1, "supersede", @system} in events(ProjectList)
      end)
    end
  end

  describe "a closed project" do
    test "may be covered until the VM confirms a list without it", ctx do
      run(ctx, fn ->
        # Nothing was ever sent, so exOS has no access to end.
        assert ExOSAccess.closing() == []
        {:ok, _} = Projects.set(ctx.uid, ["agents", "builds", "tests"])
        assert ExOSAccess.closing() == []

        # Sent and not confirmed: the VM can have it.
        next!(waiting())
        {:ok, _} = Projects.set(ctx.uid, ["agents", "builds"])
        assert ExOSAccess.closing() == ["tests"]
        next!(waiting())
        assert ExOSAccess.closing() == ["tests"]

        # Confirmed, and then the next one is closed. Both orders of the two
        # lists count until the later one is in force.
        next!(ready(2))
        assert ExOSAccess.closing() == []
        {:ok, _} = Projects.set(ctx.uid, [])
        assert ExOSAccess.closing() == ["agents", "builds"]
        assert %{list: %{revision: 3, projects: []}} = next!(ready(2))
        assert ExOSAccess.closing() == ["agents", "builds"]
        next!(ready(3))
        assert ExOSAccess.closing() == []

        # A project that is open again is not closed.
        {:ok, _} = Projects.set(ctx.uid, ["builds"])
        next!(ready(3))
        next!(ready(4))
        {:ok, _} = Projects.set(ctx.uid, ["agents"])
        assert ExOSAccess.closing() == ["builds"]
        {:ok, _} = Projects.set(ctx.uid, ["builds", "agents"])
        assert ExOSAccess.closing() == []
      end)
    end

    test "is not confirmed by the number of the list alone", ctx do
      run(ctx, fn ->
        {:ok, _} = Projects.set(ctx.uid, ["agents", "builds"])
        next!(waiting())
        next!(%{ready(1) | "projects" => ["agents", "builds"]})
        {:ok, _} = Projects.set(ctx.uid, ["agents"])
        assert %{list: %{revision: 2}} = next!(ready(1))
        late = %{ready(2) | "state" => "refused", "projects" => ["agents", "builds"]}

        for report <- [
              # Incus has not answered the VM. After a start it names no project.
              Map.put(late, "reason", "incus_unavailable"),
              Map.merge(late, %{"reason" => "incus_unavailable", "projects" => []}),
              # The reason of the list before, while the new one is under way.
              Map.put(late, "reason", "listener_unavailable"),
              Map.delete(ready(2), "projects"),
              %{ready(2) | "projects" => "agents"}
            ] do
          # It has arrived, so it is not sent again.
          assert %{list: %{revision: 2, current_state: "sent"}, in_force: true} = next!(report)
          assert ExOSAccess.closing() == ["builds"]
        end

        # A refusal for another reason, without the project, is an answer.
        next!(Map.merge(late, %{"reason" => "listener_unavailable", "projects" => ["agents"]}))
        assert ExOSAccess.list().current_state == "confirmed"
        assert ExOSAccess.closing() == []
      end)
    end
  end

  describe "certificates" do
    test "the first one is recorded when the VM names it", ctx do
      run(ctx, fn ->
        next!(waiting())
        assert ExOSAccess.certificate() == nil
        next!(ready(1))
        next!(ready(1))

        assert %{current_state: "current", generation: 1} = found = ExOSAccess.certificate()
        assert found.fingerprint == print("a")
        assert DateTime.to_unix(found.not_after, :millisecond) == @not_after
        assert events(ExOSCertificate) == [{"a", "name", @system}]
        # The present one is never revoked.
        assert ExOSAccess.list().revoked == []
      end)
    end

    test "the owner replaces it, once", ctx do
      run(ctx, fn ->
        next!(waiting())
        next!(ready(1))
        assert ExOSAccess.replace(ctx.uid + 1) == {:error, :no_owner_actor}

        assert {:ok, %{current_state: "replacing"}} = ExOSAccess.replace(ctx.uid)
        assert {:ok, %{current_state: "replacing"}} = ExOSAccess.replace(ctx.uid)

        # It asks for the next generation, also after a stop of the server.
        for _ <- 1..2,
            do: assert(%{list: %{revision: 2, generation: 2, revoked: []}} = next!(ready(1)))

        assert %{list: %{revision: 2}, in_force: true} = next!(ready(2, "a", 1))

        # The VM names another one. The earlier one must not work any more.
        assert %{list: list} = next!(ready(2, "b", 2))
        assert %{revision: 3, generation: 2} = list
        assert list.revoked == [print("a")]
        assert %{in_force: true} = next!(ready(3, "b", 2))

        assert events(ExOSCertificate) == [
                 {"a", "name", @system},
                 {"a", "replace", ctx.owner},
                 {"a", "confirm", @system},
                 {"b", "name", @system}
               ]
      end)
    end

    test "one that was lost is revoked, and can come back", ctx do
      run(ctx, fn ->
        next!(waiting())
        next!(ready(1))

        # A reset of the VM: no numbers and no certificate, and the same list.
        assert %{list: %{revision: 1}} = next!(waiting())
        assert ExOSAccess.certificate().fingerprint == print("a")

        assert %{list: %{revision: 2, generation: 1, revoked: revoked}} = next!(ready(1, "b", 1))
        assert revoked == [print("a")]

        # A restored backup brings the first one back.
        assert %{list: %{revision: 3, generation: 1, revoked: revoked}} = next!(ready(2, "a", 1))
        assert revoked == [print("b")]

        assert events(ExOSCertificate) == [
                 {"a", "name", @system},
                 {"a", "lose", @system},
                 {"b", "name", @system},
                 {"b", "lose", @system},
                 {"a", "return", @system}
               ]
      end)
    end

    test "one that was replaced stays replaced when a backup brings it back", ctx do
      run(ctx, fn ->
        next!(waiting())
        next!(ready(1))
        {:ok, _} = ExOSAccess.replace(ctx.uid)
        next!(ready(1))
        next!(ready(2, "b", 2))
        next!(ready(3, "b", 2))

        restored =
          waiting(%{"revision" => 1, "generation" => 1, "certificate" => certificate("a", 1)})

        assert %{list: list} = next!(restored)
        # The higher generation makes the VM replace it before it covers a project.
        assert %{revision: 4, generation: 2} = list
        assert list.revoked == [print("b")]
        assert states() == %{"a" => "replaced", "b" => "gone"}
        assert ExOSAccess.certificate() == nil

        assert %{list: %{revision: 5, revoked: revoked}} = next!(ready(4, "c", 2))
        assert revoked == Enum.sort([print("a"), print("b")])
        assert states() == %{"a" => "replaced", "b" => "gone", "c" => "current"}
      end)
    end

    test "a replaced certificate can return twice without another one being named", ctx do
      run(ctx, fn ->
        next!(waiting())
        next!(ready(1))
        {:ok, _} = ExOSAccess.replace(ctx.uid)
        next!(ready(1))
        next!(ready(2, "b", 2))
        next!(ready(3, "b", 2))

        restored =
          waiting(%{"revision" => 1, "generation" => 1, "certificate" => certificate("a", 1)})

        next!(restored)
        assert ExOSAccess.removing?()

        # The files are gone before the VM makes the new certificate.
        %{list: revoking} = next!(waiting())
        assert print("a") in revoking.revoked
        next!(damaged(revoking.revision, 2))
        refute ExOSAccess.removing?()

        next!(restored)
        assert ExOSAccess.removing?()
      end)
    end

    test "a replacement asked for while the VM is off survives a restored backup", ctx do
      run(ctx, fn ->
        next!(waiting())
        next!(ready(1))
        next!(ready(1, "b", 1))
        {:ok, _} = ExOSAccess.replace(ctx.uid)

        # The older one has the same generation, and nothing asked for a higher one yet.
        restored =
          waiting(%{"revision" => 1, "generation" => 1, "certificate" => certificate("a", 1)})

        assert %{list: %{generation: 2, revoked: revoked}} = next!(restored)
        assert revoked == [print("b")]
        assert states() == %{"a" => "current", "b" => "replaced"}
      end)
    end

    test "a replacement with no revision evidence cannot use an earlier revocation", ctx do
      run(ctx, fn ->
        next!(waiting())
        next!(ready(1))
        next!(ready(1, "b"))
        next!(ready(2, "b"))
        next!(ready(2, "a"))
        next!(ready(3, "a"))
        {:ok, replacing} = ExOSAccess.replace(ctx.uid)

        # A confirmation with no after_revision cannot establish which list
        # would prove removal, even though an older list revoked this name.
        {:ok, _} = Governed.transition(replacing, Actor.system(), "confirm")
        assert ExOSAccess.removing?()
        assert ExOSAccess.replacing?()
      end)
    end

    test "the first list can confirm an explicit zero revision", ctx do
      run(ctx, fn ->
        record!(ExOSCertificate, "replacing")
        assert ExOSAccess.list() == nil
        %{list: first} = next!(waiting(%{"certificate" => certificate("b", 2)}))
        assert first.revision == 1
        assert first.revoked == [print("a")]
        confirmed = Repo.one!(from e in Event.of(ExOSCertificate), where: e.name == "confirm")
        assert confirmed.metadata.parameters["after_revision"] == 0
        assert ExOSAccess.removing?()
        next!(ready(1, "b", 2))
        refute ExOSAccess.removing?()
      end)
    end

    test "the latest replacement revokes a restored certificate even after 64 others", ctx do
      run(ctx, fn ->
        for n <- 1..66, do: next!(ready(n, "#{n}", 1))
        %{list: restored} = next!(ready(66, "1", 1))
        next!(ready(restored.revision, "1", 1))
        {:ok, _} = ExOSAccess.replace(ctx.uid)
        %{list: requested} = next!(ready(restored.revision, "1", 1))
        %{list: revoking} = next!(ready(requested.revision, "new", requested.generation))
        assert length(revoking.revoked) == 64
        assert print("1") in revoking.revoked
        refute print("new") in revoking.revoked
        assert ExOSAccess.removing?()
        next!(ready(revoking.revision, "new", requested.generation))
        refute ExOSAccess.removing?()
      end)
    end

    test "a restored, already replaced certificate needs a fresh revocation after 64 others",
         ctx do
      run(ctx, fn ->
        next!(waiting())
        next!(ready(1))
        {:ok, _} = ExOSAccess.replace(ctx.uid)
        next!(ready(1))
        next!(ready(2, "b", 2))
        next!(ready(3, "b", 2))
        refute ExOSAccess.replacing?()

        for n <- 1..65, do: next!(ready(n + 2, "later-#{n}", 2))
        refute print("a") in ExOSAccess.list().revoked

        # The disk brings back the certificate and its trust entry together.
        restored =
          waiting(%{"revision" => 1, "generation" => 1, "certificate" => certificate("a", 1)})

        %{list: asked} = next!(restored)
        assert asked.generation == 2
        refute print("a") in asked.revoked
        assert ExOSAccess.certificate() == nil
        before = everything()
        assert %{list: ^asked} = next!(restored)
        assert everything() == before

        %{list: revoking} = next!(ready(asked.revision, "fresh", 2))
        assert length(revoking.revoked) == 64
        assert print("a") in revoking.revoked
        refute print("fresh") in revoking.revoked
        assert revoking.generation == 2
        assert ExOSAccess.removing?()
        assert ExOSAccess.replacing?()
        assert %{list: ^revoking} = next!(ready(asked.revision, "fresh", 2))
        assert ExOSAccess.removing?()

        next!(ready(revoking.revision, "fresh", 2))
        refute ExOSAccess.replacing?()

        # A second restore invalidates even that confirmation. Again only the
        # list after the VM has named another certificate can prove removal.
        %{list: again} = next!(restored)
        assert ExOSAccess.removing?()
        assert again.generation == 2
        refute print("a") in again.revoked
        %{list: second} = next!(ready(again.revision, "last", 2))
        assert print("a") in second.revoked
        assert ExOSAccess.removing?()
        next!(ready(second.revision, "last", 2))
        refute ExOSAccess.replacing?()

        assert Repo.aggregate(
                 from(e in Event.of(ExOSCertificate), where: e.name == "restore"),
                 :count
               ) == 2
      end)
    end

    test "the newest 64 earlier ones are revoked", ctx do
      run(ctx, fn ->
        for n <- 1..66, do: next!(ready(n, "#{n}", 1))
        assert %{list: list} = next!(ready(66, "66", 1))
        assert list.revoked == Enum.sort(for n <- 2..65, do: print("#{n}"))
      end)
    end
  end

  # The store is new, and the state in the VM is damaged. So the VM names no
  # certificate, and not which generations it had.
  describe "another certificate while the VM names none" do
    test "the present list goes first, and then one above every earlier number", ctx do
      run(ctx, fn ->
        next!(waiting())
        now = System.os_time(:second)
        assert {:ok, %ExOSReplacement{current_state: "asked"}} = ExOSAccess.replace(ctx.uid)

        # The VM has restarted. exOS takes the first list as the one to exceed.
        assert %{list: %{revision: 1, generation: 1}, in_force: false} = next!(waiting())
        assert ExOSAccess.replacement().current_state == "asked"

        assert %{list: list, in_force: false} = next!(damaged(1, 1))
        assert list.revision == 2
        assert list.generation in now..(now + 60)
        assert %{current_state: "sent", generation: asked} = ExOSAccess.replacement()
        assert asked == list.generation

        # It stays this list, also after a stop of the server or a lost answer.
        before = everything()
        assert %{list: ^list, in_force: false} = next!(damaged(1, 1))
        assert everything() == before
        assert %{list: %{revision: 2, generation: ^asked}} = next!(damaged(2, asked))

        # The VM has a new certificate, and nothing is replaced again.
        assert %{list: %{revision: 2}, in_force: true} = next!(ready(2, "b", asked))
        assert ExOSAccess.replacement() == nil
        assert %{current_state: "current", generation: ^asked} = ExOSAccess.certificate()

        assert events(ExOSReplacement) == [
                 {1, "ask", ctx.owner},
                 {1, "send", @system},
                 {1, "confirm", @system}
               ]

        # From then on the owner's next replacement is an ordinary one.
        {:ok, %ExOSCertificate{}} = ExOSAccess.replace(ctx.uid)
        assert %{list: %{generation: generation}} = next!(ready(2, "b", asked))
        assert generation == asked + 1
      end)
    end

    test "the owner can ask before the VM has ever reported", ctx do
      run(ctx, fn ->
        assert ExOSAccess.replace(ctx.uid + 1) == {:error, :no_owner_actor}
        assert {:ok, %{current_state: "asked"}} = ExOSAccess.replace(ctx.uid)
        assert {:ok, %{current_state: "asked"}} = ExOSAccess.replace(ctx.uid)
        assert events(ExOSReplacement) == [{1, "ask", ctx.owner}]

        # Even if its number is one that this Mac has not reached.
        assert %{list: %{revision: 1, generation: 5_000_000_000}} =
                 next!(waiting(%{"generation" => 5_000_000_000}))

        assert %{list: %{generation: 5_000_000_001}} = next!(damaged(1, 5_000_000_000))
      end)
    end

    test "a certificate that the VM then names is the one to replace", ctx do
      run(ctx, fn ->
        {:ok, _} = ExOSAccess.replace(ctx.uid)

        report =
          waiting(%{"revision" => 41, "generation" => 5, "certificate" => certificate("a", 5)})

        assert %{list: %{revision: 42, generation: 6}} = next!(report)
        assert ExOSAccess.replacement() == nil
        assert ExOSAccess.certificate().current_state == "replacing"

        # Macus found it, and the owner is the one who replaces it.
        assert events(ExOSCertificate) == [{"a", "name", @system}, {"a", "replace", ctx.owner}]
        assert events(ExOSReplacement) == [{1, "ask", ctx.owner}, {1, "confirm", @system}]
      end)
    end

    test "an older certificate from a backup does not answer the request", ctx do
      run(ctx, fn ->
        next!(waiting())
        {:ok, _} = ExOSAccess.replace(ctx.uid)
        %{list: %{generation: asked}} = next!(damaged(1, 1))

        restored = waiting(%{"generation" => 3, "certificate" => certificate("a", 3)})
        assert %{list: %{generation: ^asked}} = next!(restored)
        assert states() == %{"a" => "replacing"}
      end)
    end

    test "one that the owner had replaced is not asked about again", ctx do
      run(ctx, fn ->
        next!(waiting())
        next!(ready(1))
        {:ok, _} = ExOSAccess.replace(ctx.uid)
        next!(ready(1))
        next!(ready(2, "b", 2))
        restored = waiting(%{"generation" => 1, "certificate" => certificate("a", 1)})
        next!(restored)

        # No certificate is in use now, and the list asks for another one already.
        assert {:ok, %ExOSReplacement{}} = ExOSAccess.replace(ctx.uid)
        assert %{list: %{generation: 2}} = next!(restored)
        assert ExOSAccess.replacement() == nil
        assert states() == %{"a" => "replaced", "b" => "gone"}
      end)
    end

    test "the owner can ask once more if the VM restarted in between", ctx do
      run(ctx, fn ->
        next!(waiting())
        {:ok, _} = ExOSAccess.replace(ctx.uid)
        %{list: %{revision: 2, generation: first}} = next!(damaged(1, 1))
        assert {:ok, %{current_state: "asked"}} = ExOSAccess.replace(ctx.uid)

        assert %{list: %{revision: 2, generation: ^first}} = next!(waiting())
        assert %{list: %{revision: 3, generation: second}} = next!(damaged(2, first))
        assert second > first
        assert %{generation: ^second} = ExOSAccess.replacement()

        assert events(ExOSReplacement) == [
                 {1, "ask", ctx.owner},
                 {1, "send", @system},
                 {1, "ask", ctx.owner},
                 {1, "send", @system}
               ]
      end)
    end
  end

  # The VM made the certificate that the owner had asked for, and lost its files
  # before Macus saw it. The present list does not ask for a higher generation.
  describe "a new certificate that is damaged before Macus saw it" do
    setup ctx do
      run(ctx, fn ->
        next!(waiting())
        next!(ready(1))
        {:ok, _} = ExOSAccess.replace(ctx.uid, ready(1))
        assert %{list: %{revision: 2, generation: 2}} = next!(ready(1))
      end)

      :ok
    end

    test "is replaced when the owner asks again", ctx do
      run(ctx, fn ->
        lost = damaged(2, 2)
        assert %{in_force: true} = next!(lost)
        assert ExOSAccess.replacing?()
        before = everything()
        next!(lost)
        assert everything() == before

        assert {:ok, %ExOSReplacement{current_state: "asked"}} = ExOSAccess.replace(ctx.uid, lost)
        assert %{list: %{revision: 3, generation: asked}, in_force: false} = next!(lost)
        assert asked > 2
        next!(damaged(3, asked))

        # The next list only ends the replaced one, and asks for no other.
        assert %{list: list, in_force: false} = next!(ready(3, "b", asked))
        assert %{revision: 4, generation: ^asked, revoked: [revoked]} = list
        assert revoked == print("a")
        assert %{in_force: true} = next!(ready(4, "b", asked))
        assert states() == %{"a" => "replaced", "b" => "current"}
        refute ExOSAccess.replacing?()

        assert events(ExOSReplacement) == [
                 {1, "ask", ctx.owner},
                 {1, "send", @system},
                 {1, "confirm", @system}
               ]
      end)
    end

    test "can be asked for again if the next one is lost too", ctx do
      run(ctx, fn ->
        next!(damaged(2, 2))
        {:ok, _} = ExOSAccess.replace(ctx.uid, damaged(2, 2))
        %{list: %{generation: first}} = next!(damaged(2, 2))

        # Its list has not arrived, so there is nothing to ask again.
        assert {:ok, %ExOSCertificate{}} = ExOSAccess.replace(ctx.uid, damaged(2, 2))
        assert ExOSAccess.replacement().current_state == "sent"

        assert {:ok, %{current_state: "asked"}} = ExOSAccess.replace(ctx.uid, damaged(3, first))
        assert %{list: %{generation: second}} = next!(damaged(3, first))
        assert second > first
      end)
    end

    test "is not asked for again in any other case", ctx do
      run(ctx, fn ->
        before = everything()

        for report <- [
              nil,
              %{},
              # The list that asks for it is not there yet.
              damaged(1, 1),
              waiting(%{"revision" => 2, "generation" => 2}),
              # It works, and Macus only has not seen it.
              ready(2, "b", 2),
              Map.put(damaged(2, 2), "certificate", certificate("b", 2)),
              %{damaged(2, 2) | "reason" => "incus_unavailable"},
              Map.delete(damaged(2, 2), "start")
            ] do
          assert {:ok, %ExOSCertificate{current_state: "replacing"}} =
                   ExOSAccess.replace(ctx.uid, report)
        end

        assert everything() == before
      end)
    end

    test "is not mistaken for the damaged one that the owner replaces", ctx do
      run(ctx, fn ->
        next!(ready(2, "b", 2))
        assert %{in_force: true} = next!(ready(3, "b", 2))
        lost = damaged(3, 2)
        assert %{in_force: true} = next!(lost)
        {:ok, %ExOSCertificate{}} = ExOSAccess.replace(ctx.uid, lost)
        # Twice in a row, before the list could go.
        {:ok, %ExOSCertificate{}} = ExOSAccess.replace(ctx.uid, lost)
        assert ExOSAccess.replacement() == nil
        assert %{list: %{generation: 3}} = next!(lost)
      end)
    end
  end

  test "a certificate that nobody asked for is told apart from a replaced one", ctx do
    run(ctx, fn ->
      assert ExOSAccess.made_alone() == nil
      next!(waiting())
      next!(ready(1))
      assert ExOSAccess.made_alone() == nil
      next!(ready(1, "b", 1))
      assert %DateTime{} = ExOSAccess.made_alone()

      # A restored backup brings the first one back. That one is not new.
      next!(ready(2, "a", 1))
      assert ExOSAccess.made_alone() == nil

      {:ok, _} = ExOSAccess.replace(ctx.uid)
      assert ExOSAccess.made_alone() == nil
      next!(ready(3, "c", 2))
      assert ExOSAccess.certificate().fingerprint == print("c")
      assert ExOSAccess.made_alone() == nil
    end)
  end

  test "a report without a start or with a wrong value changes nothing", ctx do
    run(ctx, fn ->
      next!(waiting())
      next!(ready(1))
      {:ok, _} = Projects.set(ctx.uid, ["builds"])
      before = everything()
      good = ready(1, "b", 1)

      for report <- [
            nil,
            "ready",
            %{},
            %{"state" => "absent"},
            %{"state" => "unavailable"},
            %{"state" => "unknown"},
            # No seed in the VM, so no program that could say its start.
            %{"state" => "waiting"},
            Map.put(good, "state", "absent"),
            Map.put(good, "state", "new"),
            Map.delete(good, "start"),
            Map.put(good, "start", "MARK"),
            Map.put(good, "revision", 0),
            Map.put(good, "revision", "1"),
            Map.put(good, "revision", 9_007_199_254_740_991),
            Map.put(good, "generation", 1.5),
            Map.put(good, "certificate", "MARK"),
            put_in(good["certificate"]["fingerprint"], "MARK"),
            put_in(good["certificate"]["fingerprint"], String.duplicate("A", 64)),
            put_in(good["certificate"]["generation"], nil),
            put_in(good["certificate"]["not_after"], nil),
            put_in(good["certificate"]["not_after"], 253_402_300_800_000),
            Map.put(good, "corrected", %{"kind" => "projects"}),
            Map.put(good, "corrected", 7)
          ],
          do: assert({report, ExOSAccess.next(report)} == {report, {:error, :no_report}})

      assert everything() == before
      assert %{list: %{revision: 2}} = next!(good)
    end)
  end

  test "nothing but the named values of a report is kept", ctx do
    run(ctx, fn ->
      report =
        Map.merge(ready(1), %{
          "reason" => "MARK-reason",
          "projects" => ["MARK-project"],
          "skipped" => [%{"project" => "MARK-left", "reason" => "missing"}],
          "corrected" => %{"at" => 1_800_000_000_000, "kind" => "MARK-kind", "by" => "MARK"},
          "private_key" => "MARK-key"
        })

      next!(waiting())
      # A project that the list does not have is no confirmation, and not kept.
      next!(report)
      assert ExOSAccess.list().current_state == "sent"
      next!(put_in(%{report | "projects" => []}, ["certificate", "key"], "MARK-key"))
      assert length(events(ProjectList)) == 4
      refute inspect(everything(), limit: :infinity, printable_limit: :infinity) =~ "MARK"

      common = ~w(id current_state lock_version inserted_at updated_at)

      assert columns("project_lists") ==
               Enum.sort(common ++ ~w(revision generation projects revoked corrected_at))

      assert columns("exos_certificates") ==
               Enum.sort(common ++ ~w(fingerprint generation not_after))
    end)
  end

  @lists for from <- ~w(sent confirmed altered superseded),
             event <- ~w(confirm alter supersede send),
             do: {ProjectList, from, event}
  @certificates for from <- ~w(current replacing replaced gone),
                    event <- ~w(replace confirm restore lose return name),
                    do: {ExOSCertificate, from, event}
  @replacements for from <- ~w(asked sent done),
                    event <- ~w(ask send confirm),
                    do: {ExOSReplacement, from, event}

  @allowed %{
    {ProjectList, "sent", "confirm"} => "confirmed",
    {ProjectList, "confirmed", "alter"} => "altered",
    {ProjectList, "altered", "confirm"} => "confirmed",
    {ProjectList, "sent", "supersede"} => "superseded",
    {ProjectList, "confirmed", "supersede"} => "superseded",
    {ProjectList, "altered", "supersede"} => "superseded",
    {ExOSCertificate, "current", "replace"} => "replacing",
    {ExOSCertificate, "replacing", "confirm"} => "replaced",
    {ExOSCertificate, "replaced", "restore"} => "replaced",
    {ExOSCertificate, "current", "lose"} => "gone",
    {ExOSCertificate, "gone", "return"} => "current",
    {ExOSReplacement, "asked", "send"} => "sent",
    {ExOSReplacement, "sent", "ask"} => "asked",
    {ExOSReplacement, "asked", "confirm"} => "done",
    {ExOSReplacement, "sent", "confirm"} => "done"
  }

  test "the graphs are exactly these" do
    for schema <- [ProjectList, ExOSCertificate, ExOSReplacement] do
      expected = for {{^schema, from, event}, to} <- @allowed, do: {from, to, event}
      assert Governed.graph(Module.concat(schema, Transitions)) == Enum.sort(expected)
      assert [%{governs: :current_state, lock: :lock_version}] = schema.governors()
    end
  end

  test "restore records the return and counts it, and the certificate stays replaced", ctx do
    run(ctx, fn ->
      certificate = record!(ExOSCertificate, "replaced")
      assert {:ok, restored} = Governed.transition(certificate, Actor.system(), "restore")
      assert restored == Repo.get!(ExOSCertificate, certificate.id)
      assert restored.lock_version == certificate.lock_version + 1

      assert Map.drop(restored, [:lock_version, :updated_at]) ==
               Map.drop(certificate, [:lock_version, :updated_at])

      # Somebody else has recorded it since.
      assert Governed.transition(certificate, Actor.system(), "restore") ==
               {:error, :state_changed}

      assert [{"a", "restore", @system}] = events(ExOSCertificate)
    end)
  end

  for {{schema, from, event}, to} <- @allowed, from != to do
    name = schema |> Module.split() |> List.last()

    test "#{name}: #{event} moves #{from} to #{to} with one event", ctx do
      {schema, event, to} = {unquote(schema), unquote(event), unquote(to)}

      run(ctx, fn ->
        record = record!(schema, unquote(from))
        assert {:ok, changed} = Governed.transition(record, Actor.system(), event)
        assert {changed.current_state, changed.lock_version} == {to, record.lock_version + 1}
        assert Repo.get!(schema, record.id).current_state == to
        assert [{_, ^event, @system}] = events(schema)

        # The same step from the earlier state again finds another one.
        assert {:error, :state_changed} = Governed.transition(record, Actor.system(), event)
        assert length(events(schema)) == 1
      end)
    end
  end

  for {schema, from, event} = step <- @lists ++ @certificates ++ @replacements,
      not is_map_key(@allowed, step) do
    name = schema |> Module.split() |> List.last()

    test "#{name}: #{event} is refused from #{from}", ctx do
      schema = unquote(schema)

      run(ctx, fn ->
        record = record!(schema, unquote(from))

        assert Governed.transition(record, Actor.system(), unquote(event)) ==
                 {:error, :invalid_transition}

        assert Repo.get!(schema, record.id) == record
        assert events(schema) == []
      end)
    end
  end

  test "the database keeps the values, the events and one record in use", ctx do
    run(ctx, fn ->
      {:ok, _} = ExOSAccess.replace(ctx.uid)
      next!(waiting())
      next!(ready(1))
      assert ExOSAccess.replacement() == nil

      for sql <- [
            "UPDATE project_lists SET revision = 9",
            "UPDATE project_lists SET generation = 9",
            "UPDATE project_lists SET projects = '[\"other\"]'",
            "UPDATE project_lists SET revoked = '[]'",
            "UPDATE exos_certificates SET fingerprint = 'x'",
            "UPDATE exos_certificates SET generation = 9",
            "UPDATE exos_certificates SET not_after = '2099-01-01'",
            "UPDATE events SET name = 'x'",
            "DELETE FROM events",
            "DELETE FROM project_lists",
            "DELETE FROM exos_certificates"
          ],
          do: assert({:error, %Exqlite.Error{}} = Repo.query(sql), sql)

      # Not even a record that no event refers to can go.
      Repo.query!(
        "INSERT INTO project_lists (revision, generation, projects, revoked, " <>
          "current_state, inserted_at, updated_at) VALUES (9, 1, '[]', '[]', 'superseded', '', '')"
      )

      Repo.query!(
        "INSERT INTO exos_certificates (fingerprint, generation, not_after, " <>
          "current_state, inserted_at, updated_at) VALUES ('x', 1, '', 'gone', '', '')"
      )

      Repo.insert!(%ExOSReplacement{current_state: "sent"})

      for state <- ["asked", "sent"],
          do:
            assert_raise(Ecto.ConstraintError, fn ->
              Repo.insert!(%ExOSReplacement{current_state: state})
            end)

      for sql <- [
            "DELETE FROM exos_replacements WHERE current_state = 'sent'",
            "DELETE FROM project_lists WHERE revision = 9",
            "DELETE FROM exos_certificates WHERE fingerprint = 'x'"
          ],
          do: assert({:error, %Exqlite.Error{}} = Repo.query(sql), sql)

      # Two that count, whatever their two states are, and a number twice.
      for {revision, state} <- [{2, "sent"}, {2, "altered"}, {1, "superseded"}],
          do:
            assert_raise(Ecto.ConstraintError, fn ->
              Repo.insert!(%ProjectList{
                revision: revision,
                generation: 1,
                projects: [],
                revoked: [],
                current_state: state
              })
            end)

      for {name, state} <- [{"b", "current"}, {"b", "replacing"}, {"a", "gone"}],
          do:
            assert_raise(Ecto.ConstraintError, fn ->
              Repo.insert!(%ExOSCertificate{
                fingerprint: print(name),
                generation: 1,
                not_after: DateTime.utc_now(),
                current_state: state
              })
            end)
    end)
  end

  @before Enum.take_while(Migrations.all(), fn {version, _} -> version < 20_261_230_000_001 end)

  @tag store: [migrations: @before]
  test "an upgraded store keeps its projects and starts without a list", ctx do
    # Written as the earlier version did. The records of today have more columns.
    run(ctx, fn ->
      for name <- ["builds", "agents"] do
        Repo.query!(
          "INSERT INTO agent_projects (name, current_state, inserted_at, updated_at) " <>
            "VALUES (?, 'active', '2026-12-29T00:00:00.000000Z', '2026-12-29T00:00:00.000000Z')",
          [name]
        )
      end
    end)

    store = %Store{state: ctx.state, uid: ctx.uid, path: Store.path(ctx.state)}
    store = %{store | migrations: Migrations.all()}

    run(ctx, fn ->
      assert {:ok, %{applied: [20_261_230_000_001, 20_261_230_000_002 | _later], backup: backup}} =
               Migrator.migrate(store, DateTime.utc_now())

      assert File.regular?(backup)
      assert {ExOSAccess.list(), ExOSAccess.certificate()} == {nil, nil}
      assert ExOSAccess.replacement() == nil
      assert %{list: %{revision: 1, projects: ["agents", "builds"]}} = next!(waiting())
      assert %{in_force: true} = next!(ready(1))
    end)
  end

  # The reports of the VM.

  defp waiting(changes \\ %{}) do
    Map.merge(
      %{"state" => "waiting", "start" => @first, "projects" => [], "skipped" => []},
      changes
    )
  end

  defp ready(revision, name \\ "a", generation \\ 1) do
    waiting(%{
      "state" => "ready",
      "revision" => revision,
      "generation" => generation,
      "certificate" => certificate(name, generation)
    })
  end

  defp damaged(revision, generation) do
    waiting(%{
      "state" => "refused",
      "reason" => "state_damaged",
      "revision" => revision,
      "generation" => generation
    })
  end

  defp certificate(name, generation),
    do: %{"fingerprint" => print(name), "generation" => generation, "not_after" => @not_after}

  defp print(name), do: :crypto.hash(:sha256, name) |> Base.encode16(case: :lower)

  defp next!(report) do
    {:ok, result} = ExOSAccess.next(report)
    result
  end

  # A record as it would be in `state`, without a way there.
  defp record!(ProjectList, state) do
    Repo.insert!(%ProjectList{
      revision: 7,
      generation: 1,
      projects: ["agents"],
      revoked: [],
      current_state: state
    })
    |> then(&Repo.get!(ProjectList, &1.id))
  end

  defp record!(ExOSCertificate, state) do
    Repo.insert!(%ExOSCertificate{
      fingerprint: print("a"),
      generation: 1,
      not_after: DateTime.from_unix!(@not_after * 1000, :microsecond),
      current_state: state
    })
    |> then(&Repo.get!(ExOSCertificate, &1.id))
  end

  defp record!(ExOSReplacement, state) do
    Repo.insert!(%ExOSReplacement{current_state: state})
    |> then(&Repo.get!(ExOSReplacement, &1.id))
  end

  defp events(ExOSReplacement) do
    Repo.all(
      from e in Event.of(ExOSReplacement),
        join: a in assoc(e, :actor),
        order_by: e.id,
        select: {e.record_id, e.name, a.key}
    )
  end

  defp events(ProjectList) do
    Repo.all(
      from e in Event.of(ProjectList),
        join: l in ProjectList,
        on: l.id == e.record_id,
        join: a in assoc(e, :actor),
        order_by: e.id,
        select: {l.revision, e.name, a.key}
    )
  end

  defp events(ExOSCertificate) do
    Repo.all(
      from e in Event.of(ExOSCertificate),
        join: c in ExOSCertificate,
        on: c.id == e.record_id,
        join: a in assoc(e, :actor),
        order_by: e.id,
        select: {c.fingerprint, e.name, a.key}
    )
    |> Enum.map(fn {fingerprint, name, actor} -> {letter(fingerprint), name, actor} end)
  end

  defp letter(fingerprint), do: Enum.find(~w(a b c), &(print(&1) == fingerprint))

  defp states do
    for c <- Repo.all(ExOSCertificate), into: %{}, do: {letter(c.fingerprint), c.current_state}
  end

  defp parameters(name) do
    event =
      Repo.one(
        from e in Event.of(ProjectList), where: e.name == ^name, order_by: [desc: e.id], limit: 1
      )

    event.metadata.parameters
  end

  defp everything do
    for table <- ~w(project_lists exos_certificates exos_replacements events),
        do: Repo.query!("SELECT * FROM #{table} ORDER BY id").rows
  end

  defp columns(table) do
    Repo.query!("SELECT name FROM pragma_table_info('#{table}')").rows
    |> List.flatten()
    |> Enum.sort()
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
