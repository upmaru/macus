defmodule Macus.Store.Migrations do
  @moduledoc """
  The store's migrations, in order, as `{version, module}` pairs for
  `Ecto.Migrator`. They are compiled into the release, so a start never
  compiles code. Add a migration by appending a new module here; never edit
  or reorder a shipped one.
  """

  @migrations [
    {20_261_211_000_001, Macus.Store.Migrations.CreateStoreInfo},
    {20_261_211_000_002, Macus.Store.Migrations.CreateActors},
    {20_261_211_000_003, Macus.Store.Migrations.CreateTokens},
    {20_261_211_000_004, Macus.Store.Migrations.CreateDockerAndSetup},
    {20_261_226_000_001, Macus.Store.Migrations.CreateAgentClients},
    {20_261_227_000_001, Macus.Store.Migrations.CreateWorkloadRoutes},
    {20_261_227_000_002, Macus.Store.Migrations.GovernWorkloadRoutes},
    {20_261_228_000_001, Macus.Store.Migrations.CreateWorkloadDispatches},
    {20_261_228_000_002, Macus.Store.Migrations.CreateAgentGrants},
    {20_261_230_000_001, Macus.Store.Migrations.CreateExOSAccess},
    {20_261_230_000_002, Macus.Store.Migrations.CreateExOSReplacements},
    {20_261_230_000_003, Macus.Store.Migrations.CreateExOSIdentity},
    {20_261_231_000_001, Macus.Store.Migrations.CreateExOSBaselines},
    {20_261_231_000_010, Macus.Store.Migrations.CreateProjectRecords},
    {20_261_231_000_020, Macus.Store.Migrations.CreateOwnerDocuments},
    {20_270_101_000_001, Macus.Store.Migrations.CreateOwnerGrants},
    {20_270_102_000_001, Macus.Store.Migrations.CreateEvents},
    {20_270_102_000_010, Macus.Store.Migrations.AddOpeningSteps}
  ]

  @doc "Every migration this build knows."
  @spec all() :: [{pos_integer(), module()}]
  def all, do: @migrations

  @doc "The newest migration version this build knows."
  @spec latest() :: pos_integer()
  def latest, do: @migrations |> List.last() |> elem(0)

  @doc false
  # SQL refusing UPDATE and DELETE on `table`: the append-only events and
  # records that are never hard-deleted.
  def append_only(table, operations \\ [:update, :delete]) do
    for operation <- operations do
      name = "#{table}_no_#{operation}"
      verb = operation |> Atom.to_string() |> String.upcase()

      {"CREATE TRIGGER #{name} BEFORE #{verb} ON #{table} " <>
         "BEGIN SELECT RAISE(ABORT, '#{table} refuses #{verb}'); END",
       "DROP TRIGGER IF EXISTS #{name}"}
    end
  end
end
