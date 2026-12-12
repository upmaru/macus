defmodule Macus.Store.Boot do
  @moduledoc """
  Brings a started store to service before anything else of the server
  starts: pending migrations (`Macus.Store.Migrator`), the owner and system
  actors (`Macus.Store.Actor`), the one-time import of the earlier JSON
  stores (`Macus.Store.Import`) and finished setup runs
  (`Macus.Store.SetupRuns`). A failure stops the
  application's start, logged with the reason, and changes nothing more.

  It runs once in its `init/1` and returns `:ignore`, so no process stays.
  """

  use GenServer

  require Logger

  alias Macus.Store

  @doc "The boot child for a prepared store."
  @spec child_specs(Store.t()) :: [Supervisor.child_spec()]
  def child_specs(%Store{} = store) do
    [
      Supervisor.child_spec({__MODULE__, store},
        id: {__MODULE__, Macus.Configuration.gateway_dir(store.state)},
        restart: :temporary
      )
    ]
  end

  def start_link(store), do: GenServer.start_link(__MODULE__, store)

  @impl true
  def init(store) do
    case run(store) do
      :ok ->
        :ignore

      {:error, reason} ->
        Logger.error("Macus store did not start: " <> describe(reason))
        {:stop, {:store, reason}}
    end
  end

  @doc "Runs the start steps against the store's running repo."
  @spec run(Store.t(), keyword()) :: :ok | {:error, term()}
  def run(%Store{} = store, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    Store.run(store.state, fn ->
      with {:ok, _migrated} <- Store.Migrator.migrate(store, now),
           :ok <- Store.Actor.ensure(store.uid, store.account || "uid-#{store.uid}"),
           {:ok, _imported} <- Store.Import.run(store.state, store.uid, now),
           {:ok, _runs} <- Store.SetupRuns.import(store.state, store.uid) do
        :ok
      end
    end)
  end

  @doc "A one-line explanation of a start failure."
  @spec describe(term()) :: String.t()
  def describe({:store_too_new, version}),
    do:
      "store_too_new: the database records migration #{version}, which this Macus does not know; a newer Macus used this state, so install it again (the database was not changed)"

  def describe({:migration_failed, version, message}),
    do:
      "migration #{version} failed and was rolled back; the backup in server/backups is kept: #{message}"

  def describe({:backup_failed, path}),
    do: "the backup #{path} could not be written; no migration ran"

  def describe(:store_unavailable), do: "the store's repo is not running"
  def describe(other), do: Store.Import.describe(other) || Store.describe(other)
end
