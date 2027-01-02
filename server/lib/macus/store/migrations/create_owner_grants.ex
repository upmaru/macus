defmodule Macus.Store.Migrations.CreateOwnerGrants do
  @moduledoc false
  # One record for each owner grants document (`Macus.Store.OwnerGrant`), in place
  # of one in `policy_changes` for each that Macus sent and one in
  # `owner_documents` for each time that exOS had another.
  #
  # Records with the same revision and digest become one. What Macus sent keeps its
  # number. The state says what Macus knew last:
  #
  #   * The document that was `present` is `active`.
  #   * Any other that exOS had at some time is `replaced`, whatever became of its
  #     answer.
  #   * Any other that Macus sent keeps its state.
  #
  # A store from before `owner_documents` has `activated` documents and never
  # recorded what exOS has. Then none is `active`, which means as before that Macus
  # has not looked yet. Nobody knows what the document names, so the baseline keeps
  # everything until then. The next look at exOS makes the right one `active`.
  #
  # Every event is copied as it is, also with the earlier names of states.
  use Ecto.Migration

  import Macus.Store.Migrations, only: [append_only: 2]
  import Macus.Store.Migrations.Events

  def up do
    create table(:owner_grants) do
      add :revision, :integer, null: false
      add :digest, :string
      add :from_macus, :boolean, null: false
      add :approvers, :text, null: false, default: "[]"
      add :names, :text
      add :current_state, :string, null: false
      add :lock_version, :integer, null: false, default: 0
      timestamps type: :utc_datetime_usec
    end

    create_events(:owner_grant_events, :owner_grants, :owner_grant_id)

    # No digest counts as one too: exOS has no document.
    execute "CREATE UNIQUE INDEX owner_grants_document ON owner_grants " <>
              "(revision, ifnull(digest, ''))"

    # Macus uses a revision once. Somebody else can have used the same.
    create unique_index(:owner_grants, [:revision],
             where: "from_macus",
             name: :owner_grants_sent
           )

    # exOS has one at a time.
    create unique_index(:owner_grants, [:current_state],
             where: "current_state = 'active'",
             name: :owner_grants_one
           )

    copy_documents()
    copy_events()

    drop table(:policy_change_events)
    drop table(:policy_changes)
    drop table(:owner_document_events)
    drop table(:owner_documents)

    execute """
    CREATE TRIGGER owner_grants_values_fixed
    BEFORE UPDATE OF revision, digest, from_macus, approvers ON owner_grants
    BEGIN SELECT RAISE(ABORT, 'owner_grants keeps its values'); END
    """

    # They are written once it is active.
    execute """
    CREATE TRIGGER owner_grants_names_fixed BEFORE UPDATE OF names ON owner_grants
    WHEN OLD.current_state <> 'active' OR NEW.current_state <> 'active'
    BEGIN SELECT RAISE(ABORT, 'owner_grants keeps its names'); END
    """

    for {statement, _down} <- append_only("owner_grants", [:delete]), do: execute(statement)
  end

  defp copy_documents do
    execute """
    INSERT INTO owner_grants (id, revision, digest, from_macus, approvers,
      current_state, lock_version, inserted_at, updated_at)
    SELECT id, revision, digest, 1, approvers,
      CASE current_state WHEN 'activated' THEN 'replaced' ELSE current_state END,
      lock_version, inserted_at, updated_at
    FROM policy_changes ORDER BY id
    """

    execute """
    INSERT INTO owner_grants (revision, digest, from_macus, current_state,
      inserted_at, updated_at)
    SELECT revision, digest, 0, 'replaced', min(inserted_at), max(updated_at)
    FROM owner_documents AS seen
    WHERE NOT EXISTS (SELECT 1 FROM owner_grants AS sent
      WHERE sent.revision = seen.revision AND sent.digest IS seen.digest)
    GROUP BY revision, digest ORDER BY min(id)
    """

    # The last time that exOS had it. Only the last of all is `present`.
    execute """
    UPDATE owner_grants SET
      names = seen.names,
      current_state = iif(seen.current_state = 'present', 'active', 'replaced'),
      updated_at = max(owner_grants.updated_at, seen.updated_at)
    FROM owner_documents AS seen
    WHERE seen.id = (SELECT max(id) FROM owner_documents AS every
      WHERE every.revision = owner_grants.revision AND every.digest IS owner_grants.digest)
    """
  end

  # In the order of time, and never in another order than each old table had, also
  # if the clock went back. At the same time the answer comes first.
  defp copy_events do
    execute """
    INSERT INTO owner_grant_events (owner_grant_id, actor_id, domain, name, metadata,
      inserted_at, updated_at)
    SELECT document.id, actor_id, domain, name, metadata,
      old.inserted_at, old.updated_at
    FROM (
      SELECT event.*, record.revision, record.digest, 1 AS source,
        max(event.inserted_at) OVER (ORDER BY event.id) AS at
      FROM policy_change_events AS event
      JOIN policy_changes AS record ON record.id = event.policy_change_id
      UNION ALL
      SELECT event.*, record.revision, record.digest, 2,
        max(event.inserted_at) OVER (ORDER BY event.id)
      FROM owner_document_events AS event
      JOIN owner_documents AS record ON record.id = event.owner_document_id
    ) AS old
    JOIN owner_grants AS document
      ON document.revision = old.revision AND document.digest IS old.digest
    ORDER BY old.at, old.source, old.id
    """
  end
end
