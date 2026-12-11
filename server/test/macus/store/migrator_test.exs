defmodule Macus.Store.MigratorTest.AddWidgets do
  @moduledoc false
  use Ecto.Migration

  def change do
    create table(:widgets) do
      add(:name, :string)
    end
  end
end

defmodule Macus.Store.MigratorTest.Broken do
  @moduledoc false
  use Ecto.Migration

  def up do
    create table(:half_done) do
      add(:name, :string)
    end

    execute("THIS IS NOT SQL")
  end

  def down, do: :ok
end

for step <- 1..5 do
  defmodule Module.concat(Macus.Store.MigratorTest, "Noop#{step}") do
    @moduledoc false
    use Ecto.Migration

    def change, do: execute("SELECT 1", "SELECT 1")
  end
end

defmodule Macus.Store.MigratorTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Macus.{Configuration, Store}
  alias Macus.Store.{Boot, Migrations, Migrator}
  alias Macus.Store.MigratorTest.{AddWidgets, Broken}
  alias Macus.TestSupport.StoreFixtures

  @widgets 99_990_000_000_001
  @broken 99_990_000_000_002

  setup do
    root = Path.join(System.tmp_dir!(), "macus-migrator-#{System.unique_integer([:positive])}")
    gateway = Path.join([root, "state", "server"])
    File.mkdir_p!(gateway)
    for dir <- [root, Path.dirname(gateway), gateway], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(Path.dirname(gateway))
    %{state: state, uid: File.lstat!(gateway).uid}
  end

  defp migrate(context, migrations, now \\ DateTime.utc_now()) do
    store = %Store{
      state: context.state,
      uid: context.uid,
      path: Store.path(context.state),
      migrations: migrations
    }

    Store.run(context.state, fn -> Migrator.migrate(store, now) end)
  end

  defp versions(path) do
    {:ok, db} = Exqlite.Sqlite3.open(path, mode: :readonly)
    {:ok, statement} = Exqlite.Sqlite3.prepare(db, "SELECT version FROM schema_migrations")
    {:ok, rows} = Exqlite.Sqlite3.fetch_all(db, statement)
    Exqlite.Sqlite3.close(db)
    rows |> List.flatten() |> Enum.sort()
  end

  defp tables(context) do
    Store.run(context.state, fn ->
      Macus.Repo.query!("SELECT name FROM sqlite_master WHERE type = 'table'").rows
      |> List.flatten()
    end)
  end

  test "a new store migrates without a backup", context do
    StoreFixtures.start!(context.state, context.uid)
    assert "store_info" in tables(context)
    assert Migrator.backups(Migrator.directory(context.state)) == []
  end

  test "a pending migration runs after a backup of the database before it", context do
    StoreFixtures.start!(context.state, context.uid)
    latest = Migrations.latest()

    assert {:ok, %{applied: [@widgets], backup: backup}} =
             migrate(context, Migrations.all() ++ [{@widgets, AddWidgets}])

    assert Path.basename(backup) =~ ~r/\Amacus-#{latest}-#{@widgets}-\d{8}T\d{12}Z\.db\z/
    assert band(File.lstat!(backup).mode, 0o777) == 0o600
    assert band(File.lstat!(Migrator.directory(context.state)).mode, 0o777) == 0o700
    # The copy was taken before the new migration ran.
    refute @widgets in versions(backup)
    assert @widgets in versions(Store.path(context.state))
    assert "widgets" in tables(context)
    # Nothing is pending afterwards.
    assert {:ok, %{applied: [], backup: nil}} =
             migrate(context, Migrations.all() ++ [{@widgets, AddWidgets}])
  end

  test "a failed migration rolls back and keeps its backup", context do
    StoreFixtures.start!(context.state, context.uid)

    assert {:error, {:migration_failed, @broken, _message} = reason} =
             migrate(context, Migrations.all() ++ [{@broken, Broken}])

    assert Boot.describe(reason) =~ "#{@broken}"
    assert [backup] = Migrator.backups(Migrator.directory(context.state))
    refute @broken in versions(backup)
    refute @broken in versions(Store.path(context.state))
    refute "half_done" in tables(context)
  end

  test "a database migrated by a newer build is refused and left unchanged", context do
    StoreFixtures.start!(context.state, context.uid)
    assert {:ok, _} = migrate(context, Migrations.all() ++ [{@widgets, AddWidgets}])
    backups = Migrator.backups(Migrator.directory(context.state))
    before = versions(Store.path(context.state))

    assert {:error, {:store_too_new, @widgets} = reason} = migrate(context, Migrations.all())
    assert Boot.describe(reason) =~ "store_too_new"
    assert versions(Store.path(context.state)) == before
    assert "widgets" in tables(context)
    assert Migrator.backups(Migrator.directory(context.state)) == backups
  end

  test "an older build refuses to start on the newer database", context do
    StoreFixtures.start!(context.state, context.uid,
      migrations: Migrations.all() ++ [{@widgets, AddWidgets}]
    )

    {:ok, store} = Store.prepare(context.state, context.uid, account: "owner")
    assert {:error, {:store_too_new, @widgets}} = Boot.run(store)
  end

  test "only the three newest backups are kept", context do
    StoreFixtures.start!(context.state, context.uid)
    start = ~U[2026-12-11 10:00:00.000000Z]

    for step <- 1..5 do
      steps = for s <- 1..step, do: {@widgets + s, Module.concat(__MODULE__, "Noop#{s}")}
      version = @widgets + step

      assert {:ok, %{applied: [^version]}} =
               migrate(context, Migrations.all() ++ steps, DateTime.add(start, step, :second))
    end

    names =
      context.state |> Migrator.directory() |> Migrator.backups() |> Enum.map(&Path.basename/1)

    assert length(names) == 3
    assert Enum.any?(names, &(&1 =~ "-#{@widgets + 4}-#{@widgets + 5}-"))
    assert Enum.any?(names, &(&1 =~ "-#{@widgets + 2}-#{@widgets + 3}-"))
    refute Enum.any?(names, &(&1 =~ "-#{@widgets + 1}-#{@widgets + 2}-"))
  end
end
