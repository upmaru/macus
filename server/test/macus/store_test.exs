defmodule Macus.StoreTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Macus.{Configuration, Store}
  alias Macus.TestSupport.StoreFixtures

  setup do
    root = Path.join(System.tmp_dir!(), "macus-store-#{System.unique_integer([:positive])}")
    gateway = Path.join([root, "state", "server"])
    File.mkdir_p!(gateway)
    File.chmod!(root, 0o700)
    File.chmod!(Path.dirname(gateway), 0o700)
    File.chmod!(gateway, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(Path.dirname(gateway))
    %{state: state, gateway: gateway, uid: File.lstat!(gateway).uid}
  end

  test "the database lives in the gateway directory", %{state: state, gateway: gateway} do
    assert Store.path(state) == Path.join(gateway, "macus.db")
  end

  test "a missing database is created empty as 0600 before SQLite opens it", context do
    path = Store.path(context.state)
    assert {:ok, %Store{path: ^path, uid: uid}} = Store.prepare(context.state, context.uid)
    assert uid == context.uid
    assert %File.Stat{type: :regular, mode: mode} = File.lstat!(path)
    assert band(mode, 0o777) == 0o600
  end

  test "a missing gateway directory is created 0700", context do
    File.rmdir!(context.gateway)
    assert {:ok, _store} = Store.prepare(context.state, context.uid)
    assert band(File.lstat!(context.gateway).mode, 0o777) == 0o700
  end

  test "a database readable by others refuses, naming the file and its mode", context do
    path = Store.path(context.state)
    File.write!(path, "")
    File.chmod!(path, 0o644)

    assert {:error, {:unsafe_store, ^path, 0o644} = reason} =
             Store.prepare(context.state, context.uid)

    assert Store.describe(reason) =~ path
    assert Store.describe(reason) =~ "0644"
    assert band(File.lstat!(path).mode, 0o777) == 0o644
  end

  test "any group or other bit refuses", context do
    path = Store.path(context.state)
    File.write!(path, "")

    for mode <- [0o640, 0o620, 0o610, 0o604, 0o602, 0o601] do
      File.chmod!(path, mode)
      assert {:error, {:unsafe_store, ^path, ^mode}} = Store.prepare(context.state, context.uid)
    end
  end

  test "a database owned by another user refuses", context do
    path = Store.path(context.state)
    File.write!(path, "")
    File.chmod!(path, 0o600)

    # The directory check refuses a foreign directory first, so the file
    # check is exercised alone.
    assert {:error, {:unsafe_store, ^path, 0o600}} =
             Store.check_file(path, context.uid + 1, :create)

    assert Store.check_file(path, context.uid, :create) == :ok
  end

  test "a symbolic link or directory in place of the database refuses", context do
    path = Store.path(context.state)
    target = Path.join(context.gateway, "elsewhere.db")
    File.write!(target, "")
    File.chmod!(target, 0o600)
    File.ln_s!(target, path)
    assert {:error, {:unsafe_store, ^path, _mode}} = Store.prepare(context.state, context.uid)

    File.rm!(path)
    File.mkdir!(path)
    assert {:error, {:unsafe_store, ^path, _mode}} = Store.prepare(context.state, context.uid)
  end

  test "an unsafe write-ahead log refuses", context do
    wal = Store.path(context.state) <> "-wal"
    File.write!(wal, "")
    File.chmod!(wal, 0o644)
    assert {:error, {:unsafe_store, ^wal, 0o644}} = Store.prepare(context.state, context.uid)
    refute File.exists?(Store.path(context.state))
  end

  test "a gateway directory others can read refuses", context do
    File.chmod!(context.gateway, 0o755)
    assert {:error, {:unsafe_directory, _}} = Store.prepare(context.state, context.uid)
  end

  test "the repo opens the database in WAL mode with foreign keys", context do
    StoreFixtures.start!(context.state, context.uid)

    assert Store.run(context.state, fn ->
             {Macus.Repo.query!("PRAGMA journal_mode").rows,
              Macus.Repo.query!("PRAGMA foreign_keys").rows}
           end) == {[["wal"]], [[1]]}

    config = Application.fetch_env!(:macus, Macus.Repo)
    assert config[:busy_timeout] == 5_000
    assert config[:default_transaction_mode] == :immediate

    for suffix <- ["", "-wal", "-shm"], File.exists?(Store.path(context.state) <> suffix) do
      assert band(File.lstat!(Store.path(context.state) <> suffix).mode, 0o077) == 0
    end
  end

  # Migrating a brand-new WAL database through a pool can log one transient
  # "database is locked" when the pool's connections race for the first WAL
  # switch (noted with eventful's SQLite support). Macus switches the file to
  # WAL once before the pool opens, so every first start migrates cleanly.
  test "a first start on a new database migrates without a lock error", context do
    root = Path.dirname(context.gateway)

    log =
      ExUnit.CaptureLog.capture_log([level: :debug], fn ->
        for index <- 1..20 do
          state_dir = Path.join(root, "first-#{index}")
          File.mkdir_p!(Path.join(state_dir, "server"))
          File.chmod!(state_dir, 0o700)
          File.chmod!(Path.join(state_dir, "server"), 0o700)
          {:ok, state} = Configuration.new(state_dir)
          StoreFixtures.start!(state, context.uid)

          assert Store.run(state, fn ->
                   Macus.Repo.query!("SELECT count(*) FROM schema_migrations").rows
                 end) == [[length(Macus.Store.Migrations.all())]]
        end
      end)

    refute log =~ ~r/database is locked|database busy/i
  end

  test "run/2 without a store for the state is unavailable", context do
    assert Store.run(context.state, fn -> :ran end) == {:error, :store_unavailable}
  end
end
