defmodule Macus.Store.Migrations.CreateAgentGrants do
  @moduledoc false
  # What agents may reach at exOS: the projects the owner named for them
  # (`Macus.Store.AgentProject`), each agent's grants (`Macus.Store.AgentGrant`)
  # and each document sent to exOS with them (`Macus.Store.PolicyChange`).
  use Ecto.Migration

  import Macus.Store.Migrations.Events

  def change do
    create table(:agent_projects) do
      add :name, :string, null: false
      governed()
    end

    create unique_index(:agent_projects, [:name], where: "current_state = 'active'")
    create_events(:agent_project_events, :agent_projects, :agent_project_id)

    create table(:agent_grants) do
      add :principal, :string, null: false
      add :access, :string, null: false
      add :operations, :text, null: false
      add :projects, :text, null: false
      add :route_count, :integer, null: false
      governed()
    end

    # A new grant waits until the end of the earlier one is confirmed.
    create unique_index(:agent_grants, [:principal, :access],
             where: "current_state NOT IN ('refused', 'withdrawn')"
           )

    create_events(:agent_grant_events, :agent_grants, :agent_grant_id)

    create table(:policy_changes) do
      add :revision, :integer, null: false
      add :digest, :string, null: false
      governed()
    end

    create unique_index(:policy_changes, [:revision])
    create_events(:policy_change_events, :policy_changes, :policy_change_id)

    for table <- ["agent_projects", "agent_grants", "policy_changes"],
        {up, down} <- Macus.Store.Migrations.append_only(table, [:delete]) do
      execute up, down
    end
  end

  defp governed do
    add :current_state, :string, null: false
    add :lock_version, :integer, null: false, default: 0
    timestamps type: :utc_datetime_usec
  end
end
