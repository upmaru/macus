defmodule Macus.Store.Migrations.CreateExOSBaselines do
  @moduledoc false
  # The baselines that Macus made for exOS (`Macus.Store.ExOSBaseline`), the
  # images that the owner allowed for agents (`Macus.Store.AgentImage`) with their
  # exact versions (`Macus.Store.AgentImageVersion`), and the names of images in
  # an agent's agreement (`Macus.Store.AgentGrant`). An agreement from before this
  # has none, because there were none to agree to.
  use Ecto.Migration

  import Macus.Store.Migrations.Events

  def change do
    create table(:exos_baselines) do
      add :revision, :integer, null: false
      add :digest, :string, null: false
      governed()
    end

    create unique_index(:exos_baselines, [:revision])
    create_events(:exos_baseline_events, :exos_baselines, :exos_baseline_id)

    create table(:agent_images) do
      add :name, :string, null: false
      governed()
    end

    create unique_index(:agent_images, [:name], where: "current_state = 'active'")
    create_events(:agent_image_events, :agent_images, :agent_image_id)

    create table(:agent_image_versions) do
      add :agent_image_id, references(:agent_images, on_delete: :restrict), null: false
      add :fingerprint, :string, null: false
      add :released_at, :utc_datetime_usec, null: false
      add :copied, :boolean, null: false, default: false
      governed()
    end

    create unique_index(:agent_image_versions, [:agent_image_id, :fingerprint],
             where: "current_state NOT IN ('dropped', 'failed')"
           )

    create unique_index(:agent_image_versions, [:agent_image_id],
             where: "current_state = 'current'",
             name: :agent_image_versions_current
           )

    create_events(:agent_image_version_events, :agent_image_versions, :agent_image_version_id)

    # At most one baseline counts.
    counts = "current_state IN ('sent', 'stored', 'active')"

    execute "CREATE UNIQUE INDEX exos_baselines_one ON exos_baselines ((#{counts})) WHERE #{counts}",
            "DROP INDEX IF EXISTS exos_baselines_one"

    # A revision always means the same document, and a version the same image.
    fixed("exos_baselines", "revision, digest")
    fixed("agent_images", "name")
    fixed("agent_image_versions", "agent_image_id, fingerprint, released_at")

    for table <- ["exos_baselines", "agent_images", "agent_image_versions"],
        {up, down} <- Macus.Store.Migrations.append_only(table, [:delete]) do
      execute up, down
    end

    alter table(:agent_grants) do
      add :images, :text, null: false, default: "[]"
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
end
