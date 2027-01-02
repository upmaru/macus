# Proposal

## Why

[Macus #88](https://github.com/upmaru/macus/pull/88) moved bearer tokens, trust tokens and Docker state into the server’s SQLite store and added the private control socket. Agent clients and model providers build on that foundation. Two gaps remain for onboarding and upgrades. Setup can finish after the server has read the progress file, and a crash can interrupt file renames after the import transaction commits.

## What Changes

- **Ecto with SQLite.** `Macus.Repo` uses `ecto_sql` and `ecto_sqlite3` with one owner-only database, `STATE/server/macus.db`, in WAL mode. Migrations ship in the release and run at server start, after a backup copy, before any listener opens. A database newer than the build is refused, never migrated down.
- **State machines with eventful.** Records with a lifecycle (bearer tokens, trust tokens, agent clients, model providers, Docker engine state and setup runs) have a governed `current_state` changed only through `Eventful.Transit.perform/4`. Every transition writes an event with its actor, name and metadata in the same transaction. All events are in one append-only table.
- **The Mac user as the actor.** Eventful requires an actor. `actors` holds the Mac owner (UID, account name and the existing owner key `macus-owner:<uid>`), created at first start from the server's verified owner, plus `system:macus` for transitions the server makes itself, such as expiry. Owner actions from the CLI or the app's bundled `macus` act as the owner.
- **A control socket.** The server listens on `STATE/server/control.sock` (owner-only, peer UID checked) for owner administration. `macus server token`, trust tokens, `macus mcp client`, `macus models` and `macus policy` go through it instead of writing files. The gateway never serves these routes, and the app never opens the socket.
- **Import recovery.** Include bearer tokens, trust tokens, trust token redemptions and Docker state in the same import. Record filenames and digests in the transaction so startup can finish interrupted renames without repeating events. Preserve stores already imported by #88.
- **Setup history.** Collect completed runs from the current and pending progress files without delaying startup or treating a live writer as interrupted.
- **What stays outside.** `endpoint.json` (clients read it before they can connect), the access log (its byte-for-byte channel contract), agent token files (the bridge's credential), model key encryption as `add-model-providers` defines it, policy and drafts (ExOS owns them), and Incus objects.

## Capabilities

### New Capabilities

- `server-store`: the database, migrations and backups, governed state and events, actors, the control socket and the import.

### Modified Capabilities

None in main specs. `add-first-run-onboarding`, `add-model-providers` and `add-policy-drafts` store their records here and reach the server through the control socket.

## First release

In the first release, because agent client tokens and model providers depend on it. The first version of `add-first-run-onboarding` needs only the agent client record, which its task 3.2 adds here. Task 5.1 does not block it.

## Impact

- **Dependencies:** `ecto_sql`, `ecto_sqlite3` and `eventful ~> 3.5` in `server/mix.exs`.
- **Swift CLI:** `BearerTokenStore` and `TrustTokenStore` become control-socket clients. Owner administration needs the server running and says so when it is not.
- **State:** `STATE/server/macus.db`, `-wal`/`-shm` and `STATE/server/backups/`.
