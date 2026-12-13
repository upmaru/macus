defmodule Macus.Store.Migrator do
  @moduledoc """
  Runs the store's pending migrations at start.

    * A database that records a migration this build does not know (a newer
      Macus ran on it) is refused with `{:store_too_new, version}` and left
      unchanged; it is never migrated down.
    * Before any pending migration runs, the database is copied with
      `VACUUM INTO` to `<state-dir>/server/backups/macus-<from>-<to>-<time>.db`
      (0600, in a 0700 directory), and only the three newest backups are
      kept. A database with no migration yet (a new store) has nothing to
      back up.
    * Each migration runs in its own transaction. A failed one rolls back,
      keeps the backup and stops the start with `{:migration_failed,
      version, message}`.

  Runs in the process that selected the store's repo (`Macus.Store.run/2`).
  """

  import Bitwise

  alias Macus.{Configuration, PrivatePath, Store}

  @keep 3
  @missing "** FILE NOT FOUND **"

  @doc "Migrates the store. Returns the versions applied and the backup written."
  @spec migrate(Store.t(), DateTime.t()) ::
          {:ok, %{applied: [pos_integer()], backup: String.t() | nil}} | {:error, term()}
  def migrate(%Store{} = store, now \\ DateTime.utc_now()) do
    source = store.migrations || Macus.Store.Migrations.all()
    opts = options(store)
    status = Ecto.Migrator.migrations(Macus.Repo, source, opts)
    unknown = for {:up, version, @missing} <- status, do: version
    applied = for {:up, version, name} <- status, name != @missing, do: version
    pending = for {:down, version, _} <- status, do: version

    cond do
      unknown != [] ->
        {:error, {:store_too_new, Enum.max(unknown)}}

      pending == [] ->
        {:ok, %{applied: [], backup: nil}}

      true ->
        with {:ok, backup} <- backup(store, applied, pending, now),
             :ok <- run(source, pending, opts) do
          {:ok, %{applied: pending, backup: backup}}
        end
    end
  end

  defp options(store) do
    [
      dynamic_repo: Store.repo(store.state),
      log: false,
      log_migrations_sql: false,
      log_migrator_sql: false
    ]
  end

  defp run(source, pending, opts) do
    Enum.reduce_while(pending, :ok, fn version, :ok ->
      try do
        Ecto.Migrator.run(Macus.Repo, source, :up, Keyword.put(opts, :to, version))
        {:cont, :ok}
      rescue
        error -> {:halt, {:error, {:migration_failed, version, Exception.message(error)}}}
      catch
        kind, reason ->
          {:halt, {:error, {:migration_failed, version, Exception.format(kind, reason)}}}
      end
    end)
  end

  @doc "The backup directory for the selected state."
  @spec directory(Configuration.t()) :: String.t()
  def directory(%Configuration{} = state),
    do: Path.join(Configuration.gateway_dir(state), "backups")

  defp backup(_store, [], _pending, _now), do: {:ok, nil}

  defp backup(store, applied, pending, now) do
    directory = directory(store.state)
    stamp = Calendar.strftime(now, "%Y%m%dT%H%M%S%fZ")
    name = "macus-#{Enum.max(applied)}-#{Enum.max(pending)}-#{stamp}.db"
    path = Path.join(directory, name)

    with :ok <- private_dir(directory, store.uid),
         :ok <- create(path),
         {:ok, _} <- Macus.Repo.query("VACUUM INTO ?", [path]),
         :ok <- prune(directory) do
      {:ok, path}
    else
      _ ->
        File.rm(path)
        {:error, {:backup_failed, path}}
    end
  end

  defp private_dir(directory, uid) do
    case PrivatePath.private_dir(directory, uid) do
      :ok ->
        :ok

      {:error, :enoent} ->
        real = PrivatePath.system_alias(directory)

        with :ok <- :file.make_dir(real),
             :ok <- File.chmod(real, 0o700) do
          PrivatePath.private_dir(directory, uid)
        end

      error ->
        error
    end
  end

  # VACUUM INTO accepts an empty file, so the backup is born 0600.
  defp create(path) do
    with {:ok, device} <- :file.open(path, [:write, :exclusive, :raw]),
         :ok <- :file.close(device) do
      File.chmod(path, 0o600)
    end
  end

  defp prune(directory) do
    directory
    |> backups()
    |> Enum.drop(@keep)
    |> Enum.each(&File.rm/1)
  end

  @doc "The backups in `directory`, newest first."
  @spec backups(String.t()) :: [String.t()]
  def backups(directory) do
    case File.ls(directory) do
      {:ok, names} ->
        names
        |> Enum.filter(&Regex.match?(~r/\Amacus-\d+-\d+-\d{8}T\d{12}Z\.db\z/, &1))
        |> Enum.map(&Path.join(directory, &1))
        |> Enum.filter(&regular?/1)
        |> Enum.sort_by(&stamp/1, :desc)

      _ ->
        []
    end
  end

  defp regular?(path) do
    match?(
      {:ok, %File.Stat{type: :regular, mode: mode}} when band(mode, 0o077) == 0,
      File.lstat(path)
    )
  end

  defp stamp(path) do
    [_, time] = Regex.run(~r/-(\d{8}T\d{12})Z\.db\z/, path)
    time
  end
end
