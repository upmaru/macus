defmodule Macus.Store.Migrations.CreateProjectRecords do
  @moduledoc false
  # Projects of each agent: which agent has which project
  # (`Macus.Store.ProjectAccess`), what agents asked for
  # (`Macus.Store.ProjectRequest`), and the address and revision of a project
  # (`Macus.Store.AgentProject`).
  #
  # The projects of an earlier store stay. The owner named them, so they have no
  # address, and no agent gets one of them here.
  use Ecto.Migration

  import Macus.Store.Migrations.Events

  def change do
    alter table(:agent_projects) do
      add :address, :string
      add :folder_of, :string
      add :revision, :integer, null: false, default: 1
    end

    # They were named and then closed.
    execute "UPDATE agent_projects SET revision = 2 WHERE current_state = 'removed'", ""

    drop unique_index(:agent_projects, [:name], where: "current_state = 'active'")
    create unique_index(:agent_projects, [:name], where: "current_state <> 'removed'")

    # A folder belongs to its agent.
    execute "CREATE UNIQUE INDEX agent_projects_address ON agent_projects " <>
              "(address, ifnull(folder_of, '')) WHERE address IS NOT NULL",
            "DROP INDEX IF EXISTS agent_projects_address"

    # The journal of exOS has only the name. So the name of a project that Macus
    # made is in one record, for ever.
    refuse(
      "agent_projects_name_once",
      "INSERT ON agent_projects",
      "EXISTS (SELECT 1 FROM agent_projects WHERE name = NEW.name " <>
        "AND (address IS NOT NULL OR NEW.address IS NOT NULL))",
      "agent_projects gives a name once"
    )

    fixed("agent_projects", "name")

    refuse(
      "agent_projects_origin",
      "UPDATE OF address ON agent_projects",
      "(NEW.address IS NULL) <> (OLD.address IS NULL)",
      "agent_projects keeps who made the project"
    )

    counts("agent_projects")

    create table(:project_accesses) do
      add :principal, :string, null: false
      add :agent_project_id, references(:agent_projects, on_delete: :restrict), null: false
      add :ended_revision, :integer
      governed()
    end

    create unique_index(:project_accesses, [:principal, :agent_project_id],
             where: "current_state <> 'ended'"
           )

    create index(:project_accesses, [:agent_project_id])
    create_events(:project_access_events, :project_accesses, :project_access_id)
    fixed("project_accesses", "principal, agent_project_id")

    refuse(
      "project_accesses_ended_once",
      "UPDATE OF ended_revision ON project_accesses",
      "OLD.ended_revision IS NOT NULL OR OLD.current_state <> 'ended'",
      "project_accesses keeps the revision of its end"
    )

    create table(:project_requests) do
      add :principal, :string, null: false
      add :address, :string, null: false
      add :folder_of, :string
      add :kind, :string, null: false
      add :agent_project_id, references(:agent_projects, on_delete: :restrict)
      add :revision, :integer, null: false, default: 1
      add :expires_at, :utc_datetime_usec, null: false
      governed()
    end

    execute "CREATE UNIQUE INDEX project_requests_waiting ON project_requests " <>
              "(principal, address, ifnull(folder_of, '')) WHERE current_state = 'waiting'",
            "DROP INDEX IF EXISTS project_requests_waiting"

    create_events(:project_request_events, :project_requests, :project_request_id)
    fixed("project_requests", "principal, address, folder_of, expires_at")
    counts("project_requests")

    for table <- ["project_accesses", "project_requests"],
        {up, down} <- Macus.Store.Migrations.append_only(table, [:delete]) do
      execute up, down
    end

    # What Macus asked exOS for in an agreement that is in force already.
    alter table(:agent_grants) do
      add :asked, :text, null: false, default: "[]"
    end
  end

  defp governed do
    add :current_state, :string, null: false
    add :lock_version, :integer, null: false, default: 0
    timestamps type: :utc_datetime_usec
  end

  defp fixed(table, columns) do
    execute "CREATE TRIGGER #{table}_fixed BEFORE UPDATE OF #{columns} ON #{table} " <>
              "BEGIN SELECT RAISE(ABORT, '#{table} keeps its values'); END",
            "DROP TRIGGER IF EXISTS #{table}_fixed"
  end

  defp counts(table) do
    refuse(
      "#{table}_revision",
      "UPDATE OF revision ON #{table}",
      "NEW.revision <> OLD.revision + 1",
      "#{table} counts every change once"
    )
  end

  defp refuse(name, change, condition, message) do
    execute "CREATE TRIGGER #{name} BEFORE #{change} WHEN #{condition} " <>
              "BEGIN SELECT RAISE(ABORT, '#{message}'); END",
            "DROP TRIGGER IF EXISTS #{name}"
  end
end
