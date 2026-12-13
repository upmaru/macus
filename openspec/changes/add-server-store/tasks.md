# Tasks

Unit and protocol tests do not establish guest behavior; hardware acceptance uses isolated state directories. Preserve existing state on every failure.

## 1. Store

- [ ] 1.1 Add `ecto_sql`, `ecto_sqlite3` and `eventful ~> 3.3`, `Macus.Repo`, the owner-only file checks, WAL settings and the test sandbox. Verification: tests for file modes, a foreign owner and start order.
- [ ] 1.2 Run migrations at start with backups and `store_too_new`. Verification: tests for a pending migration, a failed migration keeping its backup and a newer database refused.
- [ ] 1.3 Add actors and the event table shape with append-only triggers. Verification: tests that updates and deletes on events are refused and that the owner actor matches the gateway's owner.

## 2. Records

- [ ] 2.1 Move bearer tokens and trust tokens into governed records, with verification through the repo, the cache and throttled `last_used_at`. Verification: tests for each graph's full transition list, `state_changed` under concurrency, and existing bearer and enrollment tests unchanged.
- [ ] 2.2 Move Docker engine state and add setup runs. Verification: graph tests, startup during a live run, collection after completion, dead writer recovery, PID reuse, immediate retry and crash after commit before cleanup with one event per run.
- [ ] 2.3 Add the expiry job. Verification: tests that verification refuses at expiry before the job runs.

## 3. Control socket and CLI

- [ ] 3.1 Serve `control.sock` with the peer UID check and the `/control` routes. Verification: tests for another user's connection, gateway requests for `/control` and a secret returned only at issuance.
- [ ] 3.2 Make `BearerTokenStore` and `TrustTokenStore` control-socket clients, with the server-not-running message. Verification: CLI tests against a server fixture.

## 4. Import and acceptance

- [ ] 4.1 Import the JSON files on first start. Verification: tests for valid files, a malformed file leaving everything in place, crashes before commit and after each rename, idempotent receipt recovery, changed sources, destination conflicts and a new legacy file after completion.
- [ ] 4.2 Upgrade an isolated state from the previous release with issued, revoked and trust tokens and a Docker engine, and confirm every credential behaves as before. Verification: hardware acceptance record.
