defmodule Macus.Store.Migrations.CreateOwnerDocuments do
  @moduledoc false
  # What the order of more and less needs (`Macus.Store.ExOSBaselines`): what a
  # baseline allowed, what the owner's document in exOS names
  # (`Macus.Store.SeenOwnerGrant`), and which approver entries of a document
  # are from Macus (`Macus.Store.SentOwnerGrant`). A document from before this
  # has none.
  use Ecto.Migration

  import Macus.Store.Migrations.Events

  def change do
    alter table(:exos_baselines) do
      add :projects, :text, null: false, default: "[]"
      add :limits, :text, null: false, default: "{}"
      add :size, :text, null: false, default: "{}"
    end

    alter table(:policy_changes) do
      add :approvers, :text, null: false, default: "[]"
    end

    create table(:owner_documents) do
      add :revision, :integer, null: false
      add :digest, :string
      add :names, :text, null: false
      add :current_state, :string, null: false
      add :lock_version, :integer, null: false, default: 0
      timestamps type: :utc_datetime_usec
    end

    create_events(:owner_document_events, :owner_documents, :owner_document_id)

    # exOS has one at a time.
    create unique_index(:owner_documents, [:current_state],
             where: "current_state = 'present'",
             name: :owner_documents_one
           )

    fixed("exos_baselines", "content", "projects, limits")
    fixed("policy_changes", "approvers", "approvers")
    fixed("owner_documents", "values", "revision, digest, names")

    for {up, down} <- Macus.Store.Migrations.append_only("owner_documents", [:delete]) do
      execute up, down
    end
  end

  defp fixed(table, name, columns) do
    execute "CREATE TRIGGER #{table}_#{name}_fixed BEFORE UPDATE OF #{columns} ON #{table} " <>
              "BEGIN SELECT RAISE(ABORT, '#{table} keeps its #{name}'); END",
            "DROP TRIGGER IF EXISTS #{table}_#{name}_fixed"
  end
end
