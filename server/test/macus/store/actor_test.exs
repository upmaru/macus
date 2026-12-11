defmodule Macus.Store.ActorTest.CreateGadgets do
  @moduledoc false
  use Ecto.Migration

  def change do
    create table(:gadgets) do
      add(:current_state, :string, null: false)
    end

    Macus.Store.Migrations.Events.create_events(:gadget_events, :gadgets, :gadget_id)
  end
end

defmodule Macus.Store.ActorTest do
  use ExUnit.Case, async: true

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Store.{Actor, Boot, Migrations}
  alias Macus.TestSupport.StoreFixtures

  setup do
    root = Path.join(System.tmp_dir!(), "macus-actors-#{System.unique_integer([:positive])}")
    gateway = Path.join([root, "state", "server"])
    File.mkdir_p!(gateway)
    for dir <- [root, Path.dirname(gateway), gateway], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(Path.dirname(gateway))
    %{state: state, uid: File.lstat!(gateway).uid}
  end

  test "the owner actor is the gateway's owner, and the system actor exists", context do
    StoreFixtures.start!(context.state, context.uid, account: "zack")

    Store.run(context.state, fn ->
      owner = Actor.owner(context.uid)
      assert %Actor{kind: "owner", display_name: "zack"} = owner
      # The same key the gateway gives its verified callers.
      assert owner.key == Macus.Auth.owner_key(context.uid)
      assert owner.key == "macus-owner:#{context.uid}"
      assert %Actor{kind: "system", key: "system:macus"} = Actor.system()
      assert Repo.aggregate(Actor, :count) == 2
    end)
  end

  test "a later start updates the owner's name without another actor", context do
    StoreFixtures.start!(context.state, context.uid, account: "zack")
    {:ok, store} = Store.prepare(context.state, context.uid, account: "zsiri")
    assert Boot.run(store) == :ok

    Store.run(context.state, fn ->
      assert %Actor{display_name: "zsiri"} = Actor.owner(context.uid)
      assert Repo.aggregate(Actor, :count) == 2
    end)
  end

  test "actors are never deleted", context do
    StoreFixtures.start!(context.state, context.uid)

    Store.run(context.state, fn ->
      assert_raise Exqlite.Error, ~r/actors refuses DELETE/, fn ->
        Repo.query!("DELETE FROM actors")
      end

      assert Repo.aggregate(Actor, :count) == 2
    end)
  end

  test "event tables refuse updates and deletes", context do
    StoreFixtures.start!(context.state, context.uid,
      migrations: Migrations.all() ++ [{99_990_000_000_100, __MODULE__.CreateGadgets}]
    )

    Store.run(context.state, fn ->
      %Actor{id: actor} = Actor.system()
      Repo.query!("INSERT INTO gadgets (current_state) VALUES ('new')")

      Repo.query!(
        "INSERT INTO gadget_events (gadget_id, actor_id, domain, name, metadata, inserted_at, updated_at) " <>
          "VALUES (1, ?, 'transitions', 'make', '{}', '2026-12-11', '2026-12-11')",
        [actor]
      )

      assert_raise Exqlite.Error, ~r/gadget_events refuses UPDATE/, fn ->
        Repo.query!("UPDATE gadget_events SET name = 'forged'")
      end

      assert_raise Exqlite.Error, ~r/gadget_events refuses DELETE/, fn ->
        Repo.query!("DELETE FROM gadget_events")
      end

      assert Repo.query!("SELECT name FROM gadget_events").rows == [["make"]]

      # An event's parent and actor cannot be deleted from under it.
      assert_raise Exqlite.Error, ~r/FOREIGN KEY/, fn ->
        Repo.query!("DELETE FROM gadgets")
      end
    end)
  end
end
