# Tasks

Unit and protocol tests do not establish guest behavior; hardware acceptance uses isolated state directories. Preserve existing state on every failure.

[Macus #88](https://github.com/upmaru/macus/pull/88) completed sections 1–4. Hardware acceptance 4.2 ran with eventful 3.3.0. The upgrades to 3.4.0 and 3.5.0 were subsequently verified by the Mix suite only.

## 1. Store

- [x] 1.1 Add `ecto_sql`, `ecto_sqlite3` and `eventful` (`~> 3.5` since task 1.4), `Macus.Repo`, the owner-only file checks, WAL settings and isolated test stores. Verification: tests for file modes, a foreign owner and start order.
- [x] 1.2 Run migrations at start with backups and `store_too_new`. Verification: tests for a pending migration, a failed migration keeping its backup and a newer database refused.
- [x] 1.3 Add actors and the event table shape with append-only triggers. Verification: tests that updates and deletes on events are refused and that the owner actor matches the gateway's owner.
- [x] 1.4 Write all events to one table through an eventful recorder, and move the earlier events there (design decision 5). Verification: tests of the migration with rows in every earlier event table, of an empty store, of the same schema as in a new store, of a refused earlier Macus, of events that cannot be written, of the same metadata as before, and of every governed record refusing `DELETE`.
  - `Macus.Store.Event` and `Macus.Store.Migrations.CreateEvents`, with `event_test.exs` and `create_events_test.exs`. Not tried with the store of an installed Macus.

## 2. Records

- [x] 2.1 Move bearer tokens and trust tokens into governed records, with verification through the repo, the cache and throttled `last_used_at`. Verification: tests for each graph's full transition list, `state_changed` under concurrency, and existing bearer and enrollment tests unchanged.
- [x] 2.2 Move Docker engine state and add setup runs. Verification: graph tests and import of a recorded progress file.
- [x] 2.3 Add the expiry job. Verification: tests that verification refuses at expiry before the job runs.

## 3. Control socket and CLI

- [x] 3.1 Serve `control.sock` with the peer UID check and the `/control` routes. Verification: tests for another user's connection, gateway requests for `/control` and a secret returned only at issuance.
- [x] 3.2 Make `BearerTokenStore` and `TrustTokenStore` control-socket clients, with the server-not-running message. Verification: CLI tests against a server fixture.

## 4. Import and acceptance

- [x] 4.1 Import the JSON files on first start. Verification: tests for valid files, a malformed file leaving everything in place, and a second start refusing an un-imported file.
- [x] 4.2 Upgrade an isolated state from the previous release with issued, revoked and trust tokens and a Docker engine, and confirm every credential behaves as before. Verification: hardware acceptance record.

## 5. Onboarding and restart recovery

- [ ] 5.1 Replace the provisional startup reader with asynchronous collection of the canonical and pending files from `add-first-run-onboarding`. Test the header and result format, startup during a live run, collection after completion, dead writer recovery, PID reuse, immediate retry and a crash after commit before cleanup. Verify one event per run.
- [x] 5.2 Commit the import receipt with the marker, records and events and resume verified renames before serving. Test empty inputs, redemptions, failure before commit, crashes after commit and after each rename, duplicate prevention, digest mismatch, missing files, destination conflicts and new inputs after completion. Cover #88 marker-only stores with and without legacy files.
