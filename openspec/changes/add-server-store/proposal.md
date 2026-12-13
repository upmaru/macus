# Proposal

## Why

The Macus server keeps its state in owner-only JSON files: `server/bearer-tokens.json` and `server/trust-tokens.json` (written by the Swift CLI), `server/docker.json`, and `server/endpoint.json`. That was enough for a few tokens. The proposals in flight add much more state that changes: per-agent client tokens with revocation and last use (`add-first-run-onboarding`), model providers with provisioning status and budgets (`add-model-providers`), setup runs, and Docker engine state. Rewriting whole files for every change is fragile with several writers, keeps no history of who changed what, and leaves each record's lifecycle as ad-hoc fields.

The server is already a Phoenix release that ships SQLite (`exqlite`, for the tama-dex index). ExOS core uses Ecto with SQLite. Macus should do the same, and model every record that has a lifecycle as an explicit state machine with an audit trail, using `eventful`.

## What Changes

- **Ecto with SQLite.** `Macus.Repo` uses `ecto_sql` and `ecto_sqlite3` with one owner-only database, `STATE/server/macus.db`, in WAL mode. Migrations ship in the release and run at server start, after a backup copy, before any listener opens. A database newer than the build is refused, never migrated down.
- **State machines with eventful.** Records with a lifecycle (bearer tokens, trust tokens, agent clients, model providers, Docker engine state and setup runs) have a governed `current_state` changed only through `Eventful.Transit.perform/4`. Every transition writes an event with its actor, name and metadata in the same transaction. Event tables are append-only.
- **The Mac user as the actor.** Eventful requires an actor. `actors` holds the Mac owner (UID, account name and the existing owner key `macus-owner:<uid>`), created at first start from the server's verified owner, plus `system:macus` for transitions the server makes itself, such as expiry. Owner actions from the CLI or the app's bundled `macus` act as the owner.
- **A control socket.** The server listens on `STATE/server/control.sock` (owner-only, peer UID checked) for owner administration. `macus server token`, trust tokens, `macus mcp client`, `macus models` and `macus policy` go through it instead of writing files. The gateway never serves these routes, and the app never opens the socket.
- **Import, keep the originals.** The first start of this version imports `bearer-tokens.json`, `trust-tokens.json` and `docker.json` in one transaction and renames each file to `*.imported`. A failed transaction leaves the files untouched. A committed import receipt lets the next start finish interrupted renames without repeating the import.
- **What stays outside.** `endpoint.json` (clients read it before they can connect), the access log (its byte-for-byte channel contract), agent token files (the bridge's credential), model key encryption as `add-model-providers` defines it, policy and drafts (ExOS owns them), and Incus objects.

## Capabilities

### New Capabilities

- `server-store`: the database, migrations and backups, governed state and events, actors, the control socket and the import.

### Modified Capabilities

None in main specs. `add-first-run-onboarding`, `add-model-providers` and `add-policy-drafts` store their records here and reach the server through the control socket.

## First release

In the first release, because agent client tokens and model providers depend on it.

## Impact

- **Dependencies:** `ecto_sql`, `ecto_sqlite3` and `eventful ~> 3.3` in `server/mix.exs`.
- **Swift CLI:** `BearerTokenStore` and `TrustTokenStore` become control-socket clients. Owner administration needs the server running and says so when it is not.
- **State:** `STATE/server/macus.db`, `-wal`/`-shm` and `STATE/server/backups/`.
