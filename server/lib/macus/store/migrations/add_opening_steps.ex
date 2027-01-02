defmodule Macus.Store.Migrations.AddOpeningSteps do
  @moduledoc false
  # How far the opening of a project has come (`Macus.Access.Project`), and another
  # name for one that Macus never made.
  #
  # Incus can have a project of somebody else with the name that Macus chose. Then the
  # address needs another one. The journal of exOS has only names, so that is possible
  # only as long as Macus never made the project: until then no list, baseline or owner
  # grant had its name.
  use Ecto.Migration

  @trigger "CREATE TRIGGER agent_projects_fixed BEFORE UPDATE OF name ON agent_projects "
  @fixed " BEGIN SELECT RAISE(ABORT, 'agent_projects keeps its values'); END"

  def up do
    alter table(:agent_projects) do
      add :step, :string
    end

    execute "DROP TRIGGER agent_projects_fixed"

    execute @trigger <>
              "WHEN OLD.address IS NULL OR OLD.current_state NOT IN ('opening', 'removed') OR " <>
              "EXISTS (SELECT 1 FROM events WHERE record = 'agent_projects' " <>
              "AND record_id = OLD.id AND name IN ('make', 'activate')) OR " <>
              "EXISTS (SELECT 1 FROM agent_projects WHERE name = NEW.name)" <> @fixed
  end

  def down do
    execute "DROP TRIGGER agent_projects_fixed"
    execute @trigger <> @fixed

    alter table(:agent_projects) do
      remove :step
    end
  end
end
