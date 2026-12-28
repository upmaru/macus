defmodule Macus.Store do
  @moduledoc """
  The server's own transactional store: SQLite at
  `<state-dir>/server/macus.db`, through `Macus.Repo`.

  ## File

  The database belongs to the served state's owner. `prepare/3` runs before
  anything opens it:

    * the gateway directory `<state-dir>/server` must be owner-private
      (`Macus.PrivatePath`, 0700); it is created 0700 when absent;
    * an existing `macus.db`, `macus.db-wal` or `macus.db-shm` is checked
      with `File.lstat/1`: it must be a regular file, owned by the owner UID
      and without any group or other mode bits, or the store refuses with
      `{:unsafe_store, path, mode}`, naming the file and its octal mode;
    * a missing `macus.db` is created empty with mode 0600 before SQLite
      opens it, so the database is never born with a wider mode. SQLite
      gives its `-wal` and `-shm` files the database's mode;
    * the database is switched to WAL once, before the repo's connections
      open (`busy_timeout: 5_000` and foreign keys are set per connection).

  ## Processes

  The store starts only when the server serves a state, from
  `Macus.Application`, before the gateway listeners, live sockets and the
  control socket. Its repo is registered under the state in
  `Macus.Store.Registry`, never by name, so several isolated states (tests)
  can each have their own. `run/2` selects the state's repo for the calling
  process.
  """

  import Bitwise

  alias Macus.{Configuration, PrivatePath}

  @file_name "macus.db"
  @registry Macus.Store.Registry

  @enforce_keys [:state, :uid, :path]
  defstruct @enforce_keys ++ [account: nil, migrations: nil]

  @type t :: %__MODULE__{
          state: Configuration.t(),
          uid: non_neg_integer(),
          path: String.t(),
          account: String.t() | nil,
          migrations: [{pos_integer(), module()}] | nil
        }

  @doc "The registry the store repos are registered in."
  @spec registry() :: atom()
  def registry, do: @registry

  @doc "The database path for the selected state: `<state-dir>/server/macus.db`."
  @spec path(Configuration.t()) :: String.t()
  def path(%Configuration{} = state), do: Path.join(Configuration.gateway_dir(state), @file_name)

  @doc """
  Checks the gateway directory and the database files for owner `uid` and
  creates a missing database empty with mode 0600. Changes nothing else.
  Options: `:account` (the owner's short name, default from the system user
  database) and `:migrations` (`{version, module}` pairs, default
  `Macus.Store.Migrations.all/0`).
  """
  @spec prepare(Configuration.t(), non_neg_integer(), keyword()) :: {:ok, t()} | {:error, term()}
  def prepare(%Configuration{} = state, uid, opts \\ []) when is_integer(uid) and uid >= 0 do
    directory = Configuration.gateway_dir(state)
    path = path(state)

    with :ok <- private_dir(directory, uid),
         :ok <- check_file(path <> "-wal", uid, :optional),
         :ok <- check_file(path <> "-shm", uid, :optional),
         :ok <- check_file(path, uid, :create),
         :ok <- wal(path) do
      {:ok,
       %__MODULE__{
         state: state,
         uid: uid,
         path: path,
         account: Keyword.get_lazy(opts, :account, fn -> account(uid) end),
         migrations: Keyword.get(opts, :migrations)
       }}
    end
  end

  defp private_dir(directory, uid) do
    case PrivatePath.private_dir(directory, uid) do
      :ok ->
        :ok

      {:error, :enoent} ->
        with :ok <- mkdir(PrivatePath.system_alias(directory)),
             :ok <- PrivatePath.private_dir(directory, uid) do
          :ok
        else
          _ -> {:error, {:unsafe_directory, directory}}
        end

      {:error, :unsafe} ->
        {:error, {:unsafe_directory, directory}}
    end
  end

  defp mkdir(path) do
    case :file.make_dir(path) do
      :ok -> File.chmod(path, 0o700)
      {:error, :eexist} -> :ok
      error -> error
    end
  end

  @doc false
  # The file check alone, for tests that cannot own a foreign file.
  def check_file(path, uid, missing) do
    case File.lstat(PrivatePath.system_alias(path)) do
      {:ok, %File.Stat{type: :regular, uid: ^uid, mode: mode}} when band(mode, 0o077) == 0 ->
        :ok

      {:ok, %File.Stat{mode: mode}} ->
        {:error, {:unsafe_store, path, band(mode, 0o7777)}}

      {:error, :enoent} when missing == :optional ->
        :ok

      {:error, :enoent} ->
        create(path)

      {:error, reason} ->
        {:error, {:unreadable_store, path, reason}}
    end
  end

  defp create(path) do
    real = PrivatePath.system_alias(path)

    with {:ok, device} <- :file.open(real, [:write, :exclusive, :raw]),
         :ok <- :file.close(device),
         :ok <- File.chmod(real, 0o600) do
      :ok
    else
      _ -> {:error, {:unwritable_store, path}}
    end
  end

  # WAL is a property of the database file. Setting it once, before the
  # pool's connections open, keeps them from contending for the exclusive
  # lock the first switch takes.
  defp wal(path) do
    with {:ok, db} <- Exqlite.Sqlite3.open(PrivatePath.system_alias(path)) do
      result = Exqlite.Sqlite3.execute(db, "PRAGMA journal_mode=WAL")
      Exqlite.Sqlite3.close(db)

      case result do
        :ok -> :ok
        {:error, reason} -> {:error, {:unreadable_store, path, reason}}
      end
    else
      {:error, reason} -> {:error, {:unreadable_store, path, reason}}
    end
  end

  # The owner's short name from the system user database.
  defp account(uid) do
    case System.cmd("/usr/bin/id", ["-un", Integer.to_string(uid)], stderr_to_stdout: true) do
      {name, 0} -> String.trim(name)
      _ -> "uid-#{uid}"
    end
  rescue
    _ -> "uid-#{uid}"
  end

  @doc """
  The store's children, in start order: the repo for the prepared database,
  then `Macus.Store.Boot` (migrations and the start steps), and the processes
  that work on the store.
  """
  @spec child_specs(t()) :: [Supervisor.child_spec()]
  def child_specs(%__MODULE__{} = store) do
    [repo_spec(store)] ++
      Macus.Store.Boot.child_specs(store) ++
      Macus.Store.Expiry.child_specs(store) ++ Macus.Store.RouteGate.child_specs(store)
  end

  @doc "The repo child for a prepared store, registered under its state."
  @spec repo_spec(t()) :: Supervisor.child_spec()
  def repo_spec(%__MODULE__{state: state, path: path}) do
    Supervisor.child_spec(
      {Macus.Repo, name: {:via, Registry, {@registry, key(state)}}, database: path},
      id: {Macus.Repo, key(state)}
    )
  end

  defp key(%Configuration{} = state), do: Configuration.gateway_dir(state)

  @doc "The running repo of the selected state, or nil."
  @spec repo(Configuration.t()) :: pid() | nil
  def repo(%Configuration{} = state) do
    # The registry removes an exited repo's entry asynchronously, so a lookup
    # right after it stops can still return its pid: that store is not running.
    case Registry.lookup(@registry, key(state)) do
      [{pid, _}] -> if Process.alive?(pid), do: pid
      [] -> nil
    end
  end

  @doc """
  Runs `fun` with the selected state's repo as the calling process's dynamic
  repo, restoring the previous one afterwards. `{:error,
  :store_unavailable}` when no store runs for the state.
  """
  @spec run(Configuration.t(), (-> result)) :: result | {:error, :store_unavailable}
        when result: term()
  def run(%Configuration{} = state, fun) when is_function(fun, 0) do
    case repo(state) do
      nil ->
        {:error, :store_unavailable}

      pid ->
        previous = Macus.Repo.put_dynamic_repo(pid)

        try do
          fun.()
        after
          Macus.Repo.put_dynamic_repo(previous)
        end
    end
  end

  @doc "A one-line explanation of a store failure for the server log."
  @spec describe(term()) :: String.t()
  def describe({:unsafe_store, path, mode}),
    do:
      "#{path} (mode #{octal(mode)}) must be a regular file owned by this user with no group or other permissions"

  def describe({:unreadable_store, path, reason}),
    do: "#{path} could not be checked: #{inspect(reason)}"

  def describe({:unwritable_store, path}), do: "#{path} could not be created"

  def describe({:unsafe_directory, path}),
    do: "#{path} must be a 0700 directory owned by this user"

  def describe({:store, reason}), do: Macus.Store.Boot.describe(reason)
  def describe(other), do: "unexpected store failure: #{inspect(other)}"

  defp octal(mode), do: "0" <> String.pad_leading(Integer.to_string(mode, 8), 3, "0")
end
