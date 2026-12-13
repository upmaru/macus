# Design

## Context

```
macus CLI (owner) ── STATE/server/control.sock ──▶ Macus server ── Macus.Repo ──▶ STATE/server/macus.db
Macus.app ── bundled macus ──┘                        │  Eventful.Transit.perform(record, actor, "revoke")
agents ── gateway /mcp, /runtime (no admin routes) ───┘     └─ one transaction: event row + state update
```

Today the Swift CLI writes `bearer-tokens.json` and `trust-tokens.json` with locking and atomic replacement (`GatewayDocument`), and the server re-reads them. `docker.json` records engine state. The server has no private administration socket: `runtime.sock` belongs to the Swift runtime.

`eventful` (3.3.0, MIT) attaches state machines to Ecto schemas. A `Transitions` module declares `from`/`to`/`via` transitions; `governs(:current_state, on: Event, lock: field)` binds a field to them; `Eventful.Transit.perform(resource, actor, event_name, opts)` inserts an event (`name`, `domain`, `metadata` with the changed fields, comment and parameters, the parent and the actor) and updates the resource in one `Ecto.Multi` transaction, then runs any trigger in the same transaction.

## Goals

- One transactional store for the server's own mutable state.
- Every lifecycle change explicit, validated against its graph, attributed to an actor and recorded.
- No new way for a gateway credential to administer Macus.

## Non-Goals

- Storing policy, drafts, approvals or journals (ExOS) or Incus objects (Incus).
- A database the Swift runtime or the app opens.
- Replication or remote access.

## Decisions

### 1. Repo and file

- `Macus.Repo` with `Ecto.Adapters.SQLite3`, database `STATE/server/macus.db`, `journal_mode: :wal`, `busy_timeout: 5_000`, foreign keys on, a small pool. The file and its `-wal`/`-shm` are created `0600` in the `0700` `server/` directory; the server refuses to open a database owned by another user or readable by others.
- The repo starts only when the server serves a state, from the state directory in its configuration, before the gateway, live sockets and control socket. Tests use the Ecto SQL sandbox on temporary files.

### 2. Migrations and backups

- Migrations live in `server/priv/repo/migrations` and run through `Ecto.Migrator` at start. Before running any pending migration the server writes `VACUUM INTO STATE/server/backups/macus-<from>-<to>-<time>.db` and keeps the three newest.
- If the database records a migration this build does not know (a newer Macus ran on it), the server refuses to start with `store_too_new`, naming the version, and changes nothing.
- A failed migration rolls back its transaction, keeps the backup and stops the server with the failed version.

### 3. State machines

- Every record with a lifecycle has `current_state` and `lock_version`, `use Eventful.Transitable` and `governs(:current_state, on: <Record>.Event, lock: :lock_version)`. The optimistic lock is required: eventful 3.3's update does not compare the previous state, so without it two concurrent transitions from the same state could both commit (zacksiri/eventful#15). Keep the lock after that lands.
- Transitions change only governed fields, so an event's recorded changes are the state's `from` and `to`. Other fields change through ordinary changesets in the same transaction. Event `comment` and `parameters` are bounded (1 KiB comment, 4 KiB parameters) and never hold secrets, verifiers or ciphertext.
- Graphs:
  - **bearer token:** `active` → `revoked` (revoke), `active` → `expired` (expire).
  - **trust token:** `issued` → `redeemed` (redeem), `issued` → `revoked`, `issued` → `expired`.
  - **agent client:** `active` → `rotated` (rotate, when a new token replaces it), `active` → `removed`.
  - **model provider:** `pending` → `provisioned` (provision), `provisioned` → `pending` (change, re-seal), `pending` → `failed`, `failed` → `pending` (retry), any → `removed`.
  - **docker engine:** `absent` → `creating` → `ready`, `creating` → `failed`, `ready` → `stopped` → `ready`, `failed` → `creating`.
  - **setup run:** imported once by `run_id` as `ready`, `failed` or `interrupted` with only a creation event. Never create a terminal record for a live run.
- Each graph's tests assert its full `from`/`to`/`via` list, so adding a transition is a reviewed change.
- Expiry runs in a periodic server job that transitions due records as `system:macus`; verification also treats a past `expires_at` as invalid, so a late job never extends a token.

### 4. Actors

- `actors` has `id`, `kind` (`owner`, `system`), `key` (unique), `display_name` and timestamps.
- At start the server upserts the owner actor from its verified owner (`Macus.Gateway`'s UID): `key` `macus-owner:<uid>` (the existing `Macus.Auth.owner_key/1`), `display_name` the account's short name from the system user database. It upserts `system:macus` too.
- Owner requests on the control socket act as the owner actor after the peer UID check. The server's own jobs act as `system:macus`. Agents never act on these records; a gateway principal that later needs to (none does in this change) gets its own actor kind in a new change.

### 5. Event tables

Each record type has its own event table (`bearer_token_events`, …) created by the eventful migration shape with SQLite types. Triggers refuse `UPDATE` and `DELETE` on event tables. Records are never hard-deleted (`on_delete: :restrict`); removal is a state. A later change may prune old events with an explicit retention rule.

#### Collecting setup history

Scan `STATE/setup/progress.jsonl` and `STATE/setup/pending/` asynchronously at server start and periodically thereafter. Never block server readiness on the bootstrap lock. Read stable files under a nonblocking acquisition of that lock and retry later while setup holds it. Use the final result when present. Only classify an unfinished file as interrupted once the writer is confirmed gone, using its PID and start time to guard against PID reuse. Defer ambiguous cases. Import only bounded metadata. Commit the record and creation event together under a unique run ID, treating duplicate imports as success. Keep the current progress file for the app. Remove a pending file only after commit, retrying safely after crashes. The next start preserves the previous file before replacing it as specified by `add-first-run-onboarding`.

### 6. Control socket

- `STATE/server/control.sock`, created `0600` in the `0700` directory, HTTP/1.1 over a Unix socket. Each connection's peer UID (`getpeereid`) must equal the owner's, or it is closed without a response.
- Routes under `/control`: tokens (issue, list, revoke), trust tokens (issue, list, revoke), agent clients (add, list, remove), model providers (`add-model-providers`), policy drafts (`add-policy-drafts`), and `GET /control/events` for a record's history. Responses never carry secrets except a newly issued token, once.
- The gateway's TCP listener never routes `/control`. The app never opens the socket; it runs its bundled `macus` for owner actions.
- When the server is not running, the CLI says so and how to start it. `macus start` issues the tokens it needs after the server is up.

### 7. Import

On the first start with the store, inside one transaction: create the owner and system actors, import each bearer token (verifier, principal, scopes, expiry, revocation into the matching state, with a creation event `import` by `system:macus`), each trust token and the Docker state, and persist a receipt listing original filenames and SHA-256 digests. Commit the receipt, rows and events together, even for an empty import. A malformed file aborts the transaction and leaves the files untouched. A pristine store without a receipt can retry the import.

Before serving, finish each recorded rename to `*.imported` without replacement. Accept a matching destination if the source is gone. Mark cleanup complete only after all destinations match. After a crash, resume from the committed receipt without reimporting rows or events. Stop with the affected filename and preserve both sides on mismatches, conflicting destinations, unexpected inputs or a populated store without a receipt. Once complete, any newly appearing legacy source is a conflict.

### 8. Verification on the request path

Bearer verification reads the token by verifier through the repo, with an in-memory cache invalidated on any token transition. `last_used_at` is written at most once a minute per token, outside eventful, since it is not a state change.

## Eventful requests

- zacksiri/eventful#15: check the previous state in the update.
- zacksiri/eventful#16: test and document SQLite.
- zacksiri/eventful#12: return an `Ecto.Multi`, so a transition can commit with other writes.
- zacksiri/eventful#17: README fixes.

None blocks this change: the lock covers #15, and Macus has no journal that must share a transaction.

## Risks

- **The server must run for administration.** Mitigation: tokens are useless without the server; the CLI explains and `macus start` brings it up.
- **Concurrent transitions.** Mitigation: the required `lock_version`; a stale transition fails with `state_changed` and the caller re-reads.
- **Database damage.** Mitigation: WAL, owner-only files, backups before migrations, and the imported JSON kept beside it.

## Migration

The import in decision 7. Rolling back to an earlier Macus finds `*.imported` and no JSON files: tokens issued before the upgrade are lost to the old build until the owner renames the files back. The release notes say so.
