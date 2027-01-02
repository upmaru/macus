# Design

## Context

```
macus CLI (owner) ── STATE/server/control.sock ──▶ Macus server ── Macus.Repo ──▶ STATE/server/macus.db
Macus.app ── bundled macus ──┘                        │  Eventful.Transit.perform(record, actor, "revoke")
agents ── gateway /mcp, /runtime (no admin routes) ───┘     └─ one transaction: event row + state update
```

[Macus #88](https://github.com/upmaru/macus/pull/88) established the SQLite store and owner control socket. The Swift runtime owns `runtime.sock`. Decisions 5 and 7 describe the remaining setup and import recovery work.

`eventful` (3.5.0, MIT) attaches state machines to Ecto schemas. A `Transitions` module declares `from`/`to`/`via` transitions; `governs(:current_state, on: Event, lock: field)` binds a field to them; `Eventful.Transit.perform(resource, actor, event_name, opts)` updates the resource and writes an event (`name`, `domain`, the changed fields, comment and parameters, and the actor) in one `Ecto.Multi` transaction, then runs any trigger in the same transaction. By default each event goes to a table of its record type. A module that is named as the recorder can write it somewhere else instead (decision 5).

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
- The repo starts only when the server serves a state, from the state directory in its configuration, before the gateway, live sockets and control socket. Tests start an isolated store per temporary state directory instead of a shared sandboxed database, because the gateway, live and Docker suites reach the store from many processes.

### 2. Migrations and backups

- Migrations are compiled modules listed in `Macus.Store.Migrations` (so a release never compiles code at start) and run through `Ecto.Migrator` at start. Before running any pending migration the server writes `VACUUM INTO STATE/server/backups/macus-<from>-<to>-<time>.db` and keeps the three newest.
- If the database records a migration this build does not know (a newer Macus ran on it), the server refuses to start with `store_too_new`, naming the version, and changes nothing.
- A failed migration rolls back its transaction, keeps the backup and stops the server with the failed version.

### 3. State machines

- Every record with a lifecycle has `current_state` and `lock_version`, `use Eventful.Transitable` and `governs(:current_state, on: <Record>.Event, lock: :lock_version)`. Since 3.4, eventful updates a row only while the governed field still holds the state the transition started from (zacksiri/eventful#15), so of two concurrent transitions from the same state only the first commits. The optimistic lock stays as a second check on the same update. With a recorder, eventful makes both checks also for a transition to the same state, and raises `lock_version` for it. Before, such a transition was not checked and not counted.
- Transitions change only governed fields, so an event's recorded changes are the state's `from` and `to`. Other fields change through ordinary changesets in the same transaction. Event `comment` and `parameters` are bounded (1 KiB comment, 4 KiB parameters) and never hold secrets, verifiers or ciphertext.
- Graphs:
  - **bearer token:** `active` → `revoked` (revoke), `active` → `expired` (expire).
  - **trust token:** `issued` → `redeemed` (redeem), `issued` → `revoked`, `issued` → `expired`.
  - **agent client:** `active` → `rotated` (rotate, when a new token replaces it), `active` → `removed`.
  - **model provider:** `pending` → `provisioned` (provision), `provisioned` → `pending` (change, re-seal), `pending` → `failed`, `failed` → `pending` (retry), any → `removed`.
  - **docker engine:** `absent` → `creating` → `ready`, `creating` → `failed`, `ready` → `stopped` → `ready`, `failed` → `creating`.
  - **workload route:** `direct` → `exos` (switch), `exos` → `direct` (roll_back). One record for the route of all agent requests, created by the owner's first change. Without a record the route is `direct`. Its `lock_version` is the number of route changes that bearer tokens keep (`route-workloads-through-exos`, decision 12). The number of events would not do, since the creation has one too. A database trigger refuses every update in which the lock version does not rise by exactly one with a change of state and stay the same without one. An earlier table logged the changes. No Macus has changed the route, so the migration that replaces it expects an empty log and stops on any other, without changing the database.
  - **agent project:** `active` → `removed` (remove). A name that is given again is a new record.
  - **agent grant:** `requested` → `active` (activate), `refused` (refuse), `unanswered` (lose) or `withdrawing` (withdraw), `active` and `unanswered` → `withdrawing` (withdraw), `unanswered` and `withdrawing` → `withdrawn` (confirm). What one agent may do at exOS. An agent has at most one open record for reads and one for changes.
  - **sent owner grants:** `sent` → `activated` (activate), `refused` (refuse) or `unanswered` (lose), `unanswered` → `activated` (activate) or `superseded` (supersede). One document of owner grants, stored before it is sent (`route-workloads-through-exos`, decision 12).
  - **setup run:** imported once by `run_id` as `ready`, `failed` or `interrupted` with only a creation event. Never create a terminal record for a live run.
- An exOS dispatch for an idempotency key (`workload_dispatches`) has no states. It is written once before the request is sent and never changes, so it has no events. The database refuses to change or delete it. Its digest of the request is keyed with `STATE/server/dispatch-digest.key`, which is not in the store. Each time it is sent, a row in `workload_deliveries` says until when exOS can accept it, under the same rules.
- Each graph's tests assert its full `from`/`to`/`via` list, so adding a transition is a reviewed change.
- Expiry runs in a periodic server job that transitions due records as `system:macus`; verification also treats a past `expires_at` as invalid, so a late job never extends a token.

### 4. Actors

- `actors` has `id`, `kind` (`owner`, `system`), `key` (unique), `display_name` and timestamps.
- At start the server upserts the owner actor from its verified owner (`Macus.Gateway`'s UID): `key` `macus-owner:<uid>` (the existing `Macus.Auth.owner_key/1`), `display_name` the account's short name from the system user database. It upserts `system:macus` too.
- Owner requests on the control socket act as the owner actor after the peer UID check. The server's own jobs act as `system:macus`. Agents never act on these records; a gateway principal that later needs to (none does in this change) gets its own actor kind in a new change.

### 5. One table of events

All events are in one table, `events`. `Macus.Store.Event` is its schema and the recorder that each record's `Event` module names (`use Eventful, recorder: Macus.Store.Event`). The same function writes the first event of a new record. So there is one way to write an event.

| Column | Content |
| --- | --- |
| `record`, `record_id` | The table of the record, such as `bearer_tokens`, and its number there |
| `actor_id` | Who did it, a foreign key to `actors` |
| `domain`, `name` | As eventful gives them, such as `transitions` and `revoke` |
| `metadata` | JSON with `changes`, `comment` and `parameters` |
| `inserted_at`, `updated_at` | The time of the event |

**Why one.** Earlier each record type had its own event table (`bearer_token_events`, …), because eventful had no other way. All 19 had the same columns. Each new record needed one more, with its indexes, its triggers and its schema. The history of a change over more than one record was in several tables without a common order. Now a new record needs none of this, and the number of an event gives the order over all records. That also means that a query has to name the record, which `Macus.Store.Event.of/1` does.

**No foreign key to the record.** A key can only mean one table, so the database no longer checks that the record of an event exists. An event still always has its record:

- Both are written in one transaction. If one of the two fails, neither is there.
- A record never goes away later. A trigger on every governed table refuses `DELETE`, and removal is a state. A test goes through all governed records, so a new one without the trigger fails it.

What is lost is the check of a wrong number that Macus itself would write. The number comes from the record in the same call, and nobody else writes to this database.

Triggers refuse `UPDATE` and `DELETE` on `events`. The actor keeps its foreign key. A later change may prune old events with an explicit retention rule.

**The migration** copies every event with its actor, domain, name, metadata and times, and then drops the old tables. The order is that of time, and never another one than an old table had, also if the clock went back. An event gets a new number, which nothing else refers to. Old and new Macus cannot share the store, as for every migration: the earlier one refuses with `store_too_new`.

The table is not called a journal. That word is for the journal of exOS, which is another thing.

#### Collecting setup history

#88 reads provisional `run` and `status` lines at boot. With `add-first-run-onboarding`, read the writer’s header (`run_id`, PID and start time), progress events and final `result` line. Preserve previously imported history and deduplicate by run ID. Keep the owner, regular file and size checks for both current and pending files.

Scan `STATE/setup/progress.jsonl` and `STATE/setup/pending/` asynchronously at server start and periodically thereafter. Never block server readiness on the bootstrap lock. Read stable files under a nonblocking acquisition of that lock and retry later while setup holds it. Use the final result when present. Only classify an unfinished file as interrupted once the writer is confirmed gone, using its PID and start time to guard against PID reuse. Defer ambiguous cases. Import only bounded metadata. Commit the record and creation event together under a unique run ID, treating duplicate imports as success. Keep the current progress file for the app. Remove a pending file only after commit, retrying safely after crashes. Ignore `STATE/setup/unreadable/`, where the writer keeps earlier files without a readable header. The next start preserves the previous file before replacing it as specified by `add-first-run-onboarding`.

### 6. Control socket

- `STATE/server/control.sock`, created `0600` in the `0700` directory, HTTP/1.1 over a Unix socket. Each connection's peer UID (`getpeereid`) must equal the owner's, or it is closed without a response.
- Routes under `/control`: tokens (issue, list, revoke, and the local CLI credential `macus start` prepares), trust tokens (issue, list, revoke), the Docker engine record (read), agent clients (add, list, remove), the agent projects (read, name) and grants at exOS (read), model providers (`add-model-providers`), policy drafts (`add-policy-drafts`), and `GET /control/events` for a record's history. Responses never carry secrets except a newly issued token, once.
- The gateway's TCP listener never routes `/control`. The app never opens the socket; it runs its bundled `macus` for owner actions.
- When the server is not running, the CLI says so and how to start it. `macus start` issues the tokens it needs after the server is up.

### 7. Import

**Existing stores.** Boot ensures the owner and system actors before calling the importer. #88 writes an `imported` marker in `store_info` with the imported rows and events. A marker without a receipt remains valid when no original input remains. If an original is present, stop and identify it. Without a recorded digest the server cannot safely resume cleanup. Never infer a receipt or repeat the import.

**New imports.** Validate the owner-private regular files `bearer-tokens.json`, `trust-tokens.json`, `trust-token-redemptions.json` and `docker.json` when present. Refuse malformed files and existing rename targets before commit. Preserve token states, redemption certificates and Docker state. Verification rejects expired tokens immediately, and the expiry job records the transition as `system:macus`. Commit the marker, a receipt listing original filenames and SHA-256 digests, the rows and one `import` creation event per record by `system:macus` in one transaction, even for an empty import. A failed transaction leaves the files untouched. A pristine store with only migrations and actors may retry.

**Recovery.** A pending receipt takes precedence over the marker. Before serving, verify each remaining source against its digest and finish its move to `*.imported` without replacement: an exclusive link onto the destination, which refuses an existing destination atomically, then the unlink of the source. A pending source and destination holding one device and inode are one interrupted move: finish it by unlinking the source alone, after verifying both names are owner-private regular files carrying the recorded digest; distinct files with identical bytes are not an interrupted pair and still conflict. Accept an already renamed file only if its digest matches and the original is absent. Mark cleanup complete only after every entry holds exactly one verified destination and no source. Refuse missing pairs, conflicting destinations, unexpected or changed sources and populated stores with neither marker nor receipt. Preserve the files and report the affected path. After completion refuse any new legacy input.

### 8. Verification on the request path

Bearer verification reads the token by verifier through the repo, with an in-memory cache invalidated on any token transition. `last_used_at` is written at most once a minute per token, outside eventful, since it is not a state change.

## Eventful requests

The first four are resolved in eventful 3.4.0, and the last one in 3.5.0, which this change uses:

- zacksiri/eventful#15: every transition checks the previous state in its update.
- zacksiri/eventful#16: SQLite is tested in CI and documented.
- zacksiri/eventful#12: `Event.multi/3` returns an `Ecto.Multi`, so a transition can commit with other writes. Macus does not need it yet: it has no journal that must share a transaction.
- zacksiri/eventful#17: README fixes and `mix eventful.gen.migration`.
- A recorder in place of the events table (decision 5).

## Risks

- **The server must run for administration.** Mitigation: tokens are useless without the server; the CLI explains and `macus start` brings it up.
- **Concurrent transitions.** Mitigation: eventful's previous-state check and the `lock_version`; a stale transition fails with `state_changed` and the caller re-reads.
- **Database damage.** Mitigation: WAL, owner-only files, backups before migrations, and the imported JSON kept beside it.

## Migration

The import in decision 7. Rolling back to an earlier Macus finds `*.imported` and no JSON files: tokens issued before the upgrade are lost to the old build until the owner renames the files back. The release notes say so.
