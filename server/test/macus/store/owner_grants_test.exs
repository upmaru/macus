defmodule Macus.Store.OwnerGrantsTest do
  # What becomes of each owner grants document, whatever exOS shows next.
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Access.Grant
  alias Macus.Store.{Actor, Event, Governed, OwnerGrant, OwnerGrants}
  alias Macus.TestSupport.StoreFixtures

  # The document that each test is about, and what exOS can show instead.
  @it {10, "sha256:it"}
  @none {0, nil}
  @earlier {9, "sha256:earlier"}
  @rival {10, "sha256:rival"}
  @later {11, "sha256:later"}
  @names %{"projects" => %{"agents" => []}}

  # The state after exOS showed the document itself, no document, an earlier one,
  # another one with the same revision, and a later one.
  @macus %{
    "sent" => ~w(active sent sent sent sent),
    "unanswered" => ~w(active unanswered unanswered superseded superseded),
    "active" => ~w(active replaced replaced replaced replaced),
    "replaced" => ~w(active replaced replaced replaced replaced),
    "refused" => ~w(active refused refused refused refused),
    "superseded" => ~w(active superseded superseded superseded superseded)
  }
  @others Map.take(@macus, ["active", "replaced"])

  # What exOS had before. Nil if Macus had not looked yet.
  @before [nil, @none, @earlier, @rival, @later]

  setup do
    root = Path.join(System.tmp_dir!(), "macus-owner-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    StoreFixtures.start!(state, File.lstat!(root).uid)
    %{state: state}
  end

  for {author, states} <- [macus: @macus, others: @others], {state, expected} <- states do
    test "a document of #{author} that is #{state}, and all that exOS can show", ctx do
      {author, state} = {unquote(author), unquote(state)}
      shown = Enum.zip([@it, @none, @earlier, @rival, @later], unquote(expected))

      for before <- @before, {{revision, digest} = document, expected} <- shown do
        apart(ctx, fn ->
          it = put!(author, state, before)
          case = {state, before, document}
          assert it.current_state == state, inspect(case)
          events = events(it)
          known = Repo.all(OwnerGrant)
          new? = document not in Enum.map(known, &{&1.revision, &1.digest})
          same? = OwnerGrants.active() && id(OwnerGrants.active()) == document

          seen = OwnerGrants.seen!(revision, digest, @names)
          assert {id(seen), seen.current_state} == {document, "active"}, inspect(case)
          # Exactly one is active, and only a new document is a new record.
          assert OwnerGrants.active() == Repo.get!(OwnerGrant, seen.id)
          assert Repo.aggregate(OwnerGrant, :count) == length(known) + if(new?, do: 1, else: 0)
          unless same?, do: assert(OwnerGrants.active().names == @names, inspect(case))

          now = Repo.get!(OwnerGrant, it.id)
          assert now.current_state == expected, inspect(case)
          assert {id(now), now.from_macus, now.approvers} == {id(it), it.from_macus, it.approvers}
          assert length(events(it)) == length(events) + if(expected == state, do: 0, else: 1)

          # The same one again records nothing.
          all = {Repo.all(OwnerGrant), Repo.aggregate(Event.of(OwnerGrant), :count)}
          assert OwnerGrants.seen!(revision, digest, %{}).id == seen.id
          assert {Repo.all(OwnerGrant), Repo.aggregate(Event.of(OwnerGrant), :count)} == all

          # exOS can go back to it from there, also more than once.
          for _ <- 1..2 do
            assert %{id: id, current_state: "active"} = see!(@it)
            assert {id, OwnerGrants.active().id} == {it.id, it.id}
            see!(@later)
            assert Repo.get!(OwnerGrant, it.id).current_state == "replaced"
          end
        end)
      end
    end
  end

  test "no document is another record than one with the revision 0, and is known once", ctx do
    apart(ctx, fn ->
      # Macus has not looked yet.
      assert OwnerGrants.active() == nil
      assert %{revision: 0, digest: nil, from_macus: false} = none = see!(@none)
      assert OwnerGrants.active() == none
      see!({0, "sha256:zero"})
      assert see!(@none).id == none.id

      for digest <- [nil, "sha256:zero"] do
        assert_raise Ecto.ConstraintError, ~r/owner_grants_document/, fn ->
          Repo.insert!(%OwnerGrant{
            revision: 0,
            digest: digest,
            from_macus: false,
            current_state: "replaced"
          })
        end
      end
    end)
  end

  test "Macus uses a revision once, and none that somebody else has used", ctx do
    apart(ctx, fn ->
      soon = System.os_time(:second) + 1_000
      see!({soon, "sha256:x"})
      see!({soon + 1, "sha256:y"})
      # exOS has an earlier one again.
      assert OwnerGrants.next_revision(soon - 1) == soon + 2
      # Only what Macus sent counts for an access that exOS never had.
      assert OwnerGrants.after_sent() == 1
      OwnerGrants.create!(soon + 2, "sha256:z")
      assert OwnerGrants.after_sent() == soon + 3
      assert OwnerGrants.next_revision(0) == soon + 3

      assert_raise Ecto.ConstraintError, ~r/revision/, fn ->
        OwnerGrants.create!(soon + 2, "sha256:other")
      end
    end)
  end

  test "only what Macus sent says whether it was refused and has approvers of Macus", ctx do
    apart(ctx, fn ->
      see!(@earlier)
      refute OwnerGrants.sent?() or OwnerGrants.open?() or OwnerGrants.refused?()
      it = put!(:macus, "refused", nil)
      assert OwnerGrants.sent?() and OwnerGrants.refused?()
      see!(@rival)
      assert OwnerGrants.refused?()
      assert OwnerGrants.approvers(10, "sha256:it") == ["agents"]

      for {revision, digest} <- [@earlier, @rival, @none, {99, "sha256:x"}],
          do: assert(OwnerGrants.approvers(revision, digest) == [])

      # exOS has it after all.
      see!(@it)
      refute OwnerGrants.refused?()
      assert events(it) == ["send", "refuse", "activate"]
    end)
  end

  test "an answer that a stopped process waited for can still arrive", ctx do
    apart(ctx, fn ->
      it = put!(:macus, "sent", nil)
      assert OwnerGrants.open?()
      OwnerGrants.abandon!()
      assert Repo.get!(OwnerGrant, it.id).current_state == "unanswered"
      see!(@earlier)
      assert OwnerGrants.open?()
      see!(@later)
      refute OwnerGrants.open?()
      assert events(it) == ["send", "lose", "supersede"]
    end)
  end

  test "a document that was sent before the owner agreed is from before, also later", ctx do
    apart(ctx, fn ->
      before? = fn grant -> for(r <- 8..13, OwnerGrants.before?(r, grant), do: r) end
      first = agree!("agent:claude")
      # One of somebody else says nothing.
      see!(@later)
      assert before?.(first) == []

      OwnerGrants.create!(10, "sha256:it")
      second = agree!("agent:codex")
      assert {before?.(first), before?.(second)} == {[], [8, 9, 10]}

      # Whatever became of it, and whatever is sent after it.
      Repo.get_by!(OwnerGrant, digest: "sha256:it") |> OwnerGrants.answer!("refuse", "x")
      OwnerGrants.create!(12, "sha256:new")
      {:ok, second} = Governed.transition(second, Actor.system(), "activate")
      assert {before?.(first), before?.(second)} == {[], [8, 9, 10]}
      assert before?.(agree!("agent:other")) == [8, 9, 10, 11, 12]
      # Without any event it is not known when the owner agreed.
      assert before?.(%Grant{id: 99}) == Enum.to_list(8..13)
    end)
  end

  test "the names change only when a document becomes active", ctx do
    apart(ctx, fn ->
      put!(:macus, "sent", @earlier)

      for state <- ["sent", "replaced"] do
        see!(@none)
        sql = "UPDATE owner_grants SET names = '{\"x\":1}' WHERE current_state = '#{state}'"
        assert {:error, %{message: "owner_grants keeps its names"}} = Repo.query(sql)
      end

      assert %{names: %{}} = see!(@earlier)
      assert %{names: @names} = OwnerGrants.seen!(10, "sha256:it", @names)
    end)
  end

  defp agree!(principal) do
    grant = %Grant{
      principal: principal,
      access: "changes",
      operations: ["x"],
      projects: ["agents"],
      route_count: 0
    }

    grant = Repo.insert!(grant)
    {:ok, _event} = Governed.created(grant, Actor.system(), "request")
    grant
  end

  # Brings the document into `state`, after exOS had `before`. A replaced and a
  # superseded one need another document, which is `before` if that is possible.
  defp put!(author, state, before) do
    if before, do: see!(before)
    if author == :macus, do: put!(state), else: other!(state)
    Repo.one!(from g in OwnerGrant, where: g.digest == "sha256:it")
  end

  defp put!("sent"), do: OwnerGrants.create!(10, "sha256:it", ["agents"])
  defp put!("refused"), do: "sent" |> put!() |> OwnerGrants.answer!("refuse", "x")
  defp put!("unanswered"), do: "sent" |> put!() |> OwnerGrants.answer!("lose", "x")

  defp put!("active") do
    put!("sent")
    see!(@it)
  end

  defp put!("replaced") do
    put!("active")
    see!(@earlier)
  end

  defp put!("superseded") do
    put!("unanswered")
    see!({12, "sha256:much later"})
  end

  defp other!("active"), do: see!(@it)

  defp other!("replaced") do
    see!(@it)
    see!(@earlier)
  end

  defp see!({revision, digest}), do: OwnerGrants.seen!(revision, digest, %{})
  defp id(grant), do: {grant.revision, grant.digest}

  defp events(grant) do
    Repo.all(from e in Event.of(grant), order_by: e.id, select: e.name)
  end

  # Runs against the store and leaves nothing there.
  defp apart(ctx, fun) do
    assert {:error, :done} =
             Store.run(ctx.state, fn ->
               Repo.transaction(fn ->
                 fun.()
                 assert Repo.query!("PRAGMA foreign_key_check").rows == []
                 Repo.rollback(:done)
               end)
             end)
  end
end
