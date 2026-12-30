defmodule Macus.Store.Migrations.CreateExOSAccess do
  @moduledoc false
  # What exOS may use in Incus: each list of projects that Macus signs
  # (`Macus.Store.ProjectList`) and each certificate that the VM named
  # (`Macus.Store.ExOSCertificate`). Neither has a key.
  use Ecto.Migration

  import Macus.Store.Migrations.Events

  @lists ~w(revision generation projects revoked)
  @certificates ~w(fingerprint generation not_after)

  def change do
    create table(:project_lists) do
      add :revision, :integer, null: false
      add :generation, :integer, null: false
      add :projects, :text, null: false
      add :revoked, :text, null: false
      add :corrected_at, :utc_datetime_usec
      governed()
    end

    create unique_index(:project_lists, [:revision])
    create_events(:project_list_events, :project_lists, :project_list_id)

    create table(:exos_certificates) do
      add :fingerprint, :string, null: false
      add :generation, :integer, null: false
      add :not_after, :utc_datetime_usec, null: false
      governed()
    end

    create unique_index(:exos_certificates, [:fingerprint])
    create_events(:exos_certificate_events, :exos_certificates, :exos_certificate_id)

    # At most one list counts, and at most one certificate is in use.
    one("project_lists", "'sent', 'confirmed', 'altered'")
    one("exos_certificates", "'current', 'replacing'")

    # A number always means the same list, and a fingerprint the same certificate.
    fixed("project_lists", @lists)
    fixed("exos_certificates", @certificates)

    for table <- ["project_lists", "exos_certificates"],
        {up, down} <- Macus.Store.Migrations.append_only(table, [:delete]) do
      execute up, down
    end
  end

  defp governed do
    add :current_state, :string, null: false
    add :lock_version, :integer, null: false, default: 0
    timestamps type: :utc_datetime_usec
  end

  defp one(table, states) do
    execute "CREATE UNIQUE INDEX #{table}_one ON #{table} ((current_state IN (#{states}))) " <>
              "WHERE current_state IN (#{states})",
            "DROP INDEX IF EXISTS #{table}_one"
  end

  defp fixed(table, columns) do
    execute "CREATE TRIGGER #{table}_fixed BEFORE UPDATE OF #{Enum.join(columns, ", ")} " <>
              "ON #{table} BEGIN SELECT RAISE(ABORT, '#{table} keeps its values'); END",
            "DROP TRIGGER IF EXISTS #{table}_fixed"
  end
end
