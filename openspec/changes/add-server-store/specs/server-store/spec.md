# server store

## Purpose

The Macus server's own transactional state, with state machines and audit events.

## ADDED Requirements

### Requirement: SQLite repository

The Macus server SHALL keep its mutable state in an Ecto repository using SQLite at `STATE/server/macus.db`, in WAL mode, owner-only, started only while the server serves a state and before any listener. The server SHALL refuse a database owned by another user or readable by others.

#### Scenario: Readable by others

- **WHEN** `macus.db` has mode `0644`
- **THEN** the server refuses to start and names the file and mode.

### Requirement: Migrations

The server SHALL run pending migrations at start after writing a backup copy to `STATE/server/backups/`, keeping the three newest, and SHALL refuse to start with `store_too_new` when the database records a migration the build does not know.

#### Scenario: Upgrade

- **WHEN** a new Macus with one new migration starts on an existing database
- **THEN** a backup exists before the migration runs, and the server serves after it commits.

#### Scenario: Older build

- **WHEN** an older Macus starts on a database migrated by a newer one
- **THEN** it refuses with `store_too_new` and the database is unchanged.

### Requirement: Governed state

Every server record with a lifecycle SHALL have a `current_state` governed by an eventful transitions module with an optimistic `lock_version`, and SHALL change state only through `Eventful.Transit.perform/4`, which records an event with its name, actor and the state's previous and new values in the same transaction. A transition not in the record's graph SHALL be refused, and a concurrent transition from a state that has since changed SHALL fail with `state_changed`.

The events of all records SHALL be in one append-only table. Each SHALL name the table and the number of its record. The creation of a record SHALL write its first event there in the transaction that writes the record. If an event cannot be written, neither its transition nor its creation SHALL be stored. The database SHALL refuse to change or delete an event and to delete a governed record.

#### Scenario: Revoke a token

- **WHEN** the owner revokes an active bearer token
- **THEN** the token is `revoked` and the events hold a `revoke` event of this token by the owner actor with `active` to `revoked`.

#### Scenario: Revoke twice concurrently

- **WHEN** two revocations of the same token run at once
- **THEN** one commits and the other fails with `state_changed`, leaving one event.

#### Scenario: Not in the graph

- **WHEN** a caller tries to move a `revoked` token to `active`
- **THEN** the transition is refused and nothing is written.

#### Scenario: The event cannot be written

- **WHEN** the database refuses the event of a transition or of a creation
- **THEN** the record keeps its state, or there is no new record.

#### Scenario: Store with one event table for each record type

- **WHEN** a store from before the one table is migrated
- **THEN** it holds every earlier event once, with the same record, actor, domain, name, metadata and times and in the same order for each record type, and none of the earlier tables.

### Requirement: Governed workload route

The route of agent requests SHALL be one governed record that is `direct` or `exos`, and `direct` while no record exists. Only a switch (`direct` to `exos`) and a rollback (`exos` to `direct`) SHALL change it, each with an event by the owner actor. Its lock version SHALL be the number of route changes. A change to the route it already has SHALL write nothing and SHALL NOT raise the count, and the database SHALL refuse to lower it.

#### Scenario: Switch and roll back

- **WHEN** the owner switches the route to `exos` and rolls it back
- **THEN** the route is `direct`, the count is 2, and the events are the creation, the switch and the rollback, all by the owner actor.

#### Scenario: Two switches at once

- **WHEN** two switches to `exos` run at once
- **THEN** one commits, the count is 1, and the other writes nothing.

#### Scenario: Store from before this record

- **WHEN** a store that never changed its route is migrated
- **THEN** its route stays `direct` and its count is 0.

#### Scenario: Earlier log with changes

- **WHEN** a store whose earlier log holds route changes is migrated
- **THEN** the migration fails with an error that says so, the database is unchanged, and the server does not start.

### Requirement: Collect completed setup runs

The server SHALL collect setup history asynchronously on startup and periodically thereafter from the canonical progress file and preserved pending files. It SHALL import a terminal result once per `run_id` with one creation event in the same transaction. It SHALL treat a missing result as `interrupted` only after acquiring the bootstrap lock and confirming the original writer has exited. The server SHALL keep the current progress file and remove a pending file only after a successful import.

#### Scenario: Server starts during setup

- **WHEN** setup still owns the bootstrap lock as the server starts
- **THEN** the server becomes available without importing an outcome and later collects the actual result without requiring a restart.

#### Scenario: Restart after a crash

- **WHEN** setup died before its final line and a retry preserved its file
- **THEN** the server records the old run as interrupted once, even if it restarts after commit but before cleanup.

### Requirement: Audit events

Event rows SHALL be append-only, enforced by the database, SHALL hold no secrets, verifiers or ciphertext, and SHALL bound comments to 1 KiB and parameters to 4 KiB. Records SHALL never be hard-deleted.

#### Scenario: Tamper

- **WHEN** a statement tries to update or delete a token event
- **THEN** the database refuses it.

### Requirement: Actors

The server SHALL keep an owner actor for the Mac user it serves, keyed `macus-owner:<uid>` with the account's short name, and a `system:macus` actor, creating both at start. Owner requests on the control socket SHALL act as the owner actor and server jobs SHALL act as `system:macus`.

#### Scenario: Expiry

- **WHEN** a bearer token passes its expiry
- **THEN** the expiry job transitions it to `expired` as `system:macus`, and verification refused it from the moment it expired.

### Requirement: Control socket

The server SHALL serve owner administration only on `STATE/server/control.sock`, owner-only, closing any connection whose peer UID is not the owner's. The gateway SHALL NOT route these requests, and responses SHALL carry no secret except a newly issued token, once.

#### Scenario: Another user

- **WHEN** a process of another user connects to the control socket
- **THEN** the connection is closed without a response.

#### Scenario: Through the gateway

- **WHEN** any gateway credential requests `/control/tokens`
- **THEN** the gateway answers not found.

### Requirement: Import from files

On first start the server SHALL import all present legacy files (`bearer-tokens.json`, `trust-tokens.json`, `trust-token-redemptions.json` and `docker.json`) in one transaction, recording one `import` event per record by `system:macus`. It SHALL rename each file to `*.imported` only after commit. A malformed file SHALL abort the import, leave every file in place and stop the server. Even for an empty import, the transaction SHALL include the `imported` marker and a receipt of imported filenames and SHA-256 digests.

Before serving, the server SHALL resume unfinished renames from that receipt without overwriting files or repeating events. For each entry it SHALL verify that exactly one of the source and destination exists with the recorded digest, or that the source and destination hold one device and inode — one interrupted move — which it SHALL finish by unlinking the source alone, after verifying both names are owner-private regular files carrying the recorded digest. Distinct files with identical bytes SHALL still conflict. It SHALL mark cleanup complete only after every entry holds exactly one verified destination and no source. It SHALL refuse unexpected or changed sources, conflicting destinations and new legacy files after completion.

#### Scenario: Restart during rename

- **WHEN** the process stops after commit with only some files renamed
- **THEN** restart verifies the renamed files and completes the remaining renames once, leaving the same rows and events.

#### Scenario: Interrupted move

- **WHEN** a crash leaves one source and its destination holding the same device and inode
- **THEN** the server verifies both names as owner-private regular files with the recorded digest, unlinks the source alone, and completes the cleanup without repeating events.

#### Scenario: Existing store with only the #88 marker

- **WHEN** an earlier import has a committed `imported` marker without a receipt
- **THEN** the server SHALL preserve the existing records and events and start normally when no legacy input remains
- **AND** if an original file is present it SHALL refuse startup without renaming or reimporting it.

#### Scenario: Existing tokens survive

- **WHEN** a state with three bearer tokens, one revoked, starts the new server
- **THEN** all three verify or are refused exactly as before, the revoked one is `revoked`, and `bearer-tokens.json.imported` exists.
