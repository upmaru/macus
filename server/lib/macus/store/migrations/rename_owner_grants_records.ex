defmodule Macus.Store.Migrations.RenameOwnerGrantsRecords do
  @moduledoc false
  # Gives the records of owner grants documents the names of their modules:
  # `policy_changes` has what Macus sent (`Macus.Store.SentOwnerGrant`), and
  # `owner_documents` what it saw in exOS (`Macus.Store.SeenOwnerGrant`).
  #
  # Every row stays in its table, with its number, and SQLite takes the foreign
  # keys along. The names of indexes and triggers, and the messages of triggers,
  # have the name of the table, so these are made again.
  use Ecto.Migration

  import Macus.Store.Migrations, only: [append_only: 1, append_only: 2]

  def up do
    drop unique_index(:policy_changes, [:revision])
    unprotect("policy_changes", "approvers")
    rename table(:policy_changes), to: table(:sent_owner_grants)
    create unique_index(:sent_owner_grants, [:revision])
    protect("sent_owner_grants", "approvers", "approvers")

    rename_events(
      {:policy_change_events, :policy_change_id},
      {:sent_owner_grant_events, :sent_owner_grant_id}
    )

    drop unique_index(:owner_documents, [:current_state], name: :owner_documents_one)
    unprotect("owner_documents", "values")
    rename table(:owner_documents), to: table(:seen_owner_grants)

    # exOS has one at a time.
    create unique_index(:seen_owner_grants, [:current_state],
             where: "current_state = 'present'",
             name: :seen_owner_grants_one
           )

    protect("seen_owner_grants", "values", "revision, digest, names")

    rename_events(
      {:owner_document_events, :owner_document_id},
      {:seen_owner_grant_events, :seen_owner_grant_id}
    )
  end

  defp rename_events({old, old_key}, {new, new_key}) do
    for key <- [old_key, :actor_id], do: drop(index(old, [key]))
    for {_create, drop} <- append_only(Atom.to_string(old)), do: execute(drop)

    rename table(old), to: table(new)
    rename table(new), old_key, to: new_key

    for key <- [new_key, :actor_id], do: create(index(new, [key]))
    for {create, _drop} <- append_only(Atom.to_string(new)), do: execute(create)
  end

  defp unprotect(table, name) do
    execute "DROP TRIGGER #{table}_#{name}_fixed"
    for {_create, drop} <- append_only(table, [:delete]), do: execute(drop)
  end

  defp protect(table, name, columns) do
    execute "CREATE TRIGGER #{table}_#{name}_fixed BEFORE UPDATE OF #{columns} ON #{table} " <>
              "BEGIN SELECT RAISE(ABORT, '#{table} keeps its #{name}'); END"

    for {create, _drop} <- append_only(table, [:delete]), do: execute(create)
  end
end
