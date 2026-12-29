# Tasks

Evidence is recorded in three separate kinds: fixtures on any Mac (1 to 4), the check of the image in CI (5.1, in upmaru/macus-appliance), and the hardware test (6). Fixtures use temporary directories and keys made for the test. None of them counts for another.

IDs with X and A are tasks of upmaru/exos and upmaru/macus-appliance. [Design decision 9](design.md#9-which-repository-does-what) describes them.

## 0. Decision

- [x] 0.1 **Owner decision:** the choices in design decisions 5, 7 and 8: a damaged key, the reserved room and the limit, ext4, and the copy of the whole disk. Verification: strict OpenSpec validation after the answers are recorded in the design and the requirements agree with them.
  - Decided by the merge of [upmaru/macus pull request 172](https://github.com/upmaru/macus/pull/172), with every choice as proposed.
- [ ] 0.2 Agree X1 to X5 with upmaru/exos and A1 to A3 with upmaru/macus-appliance. X4 reverses a decision there. Verification: a link here to the change in each repository.
  - exOS: [`add-host-state-contract`, upmaru/exos pull request 116](https://github.com/upmaru/exos/pull/116), merged. It plans X1, X2, X4 and X5, and names X3 as later work. Its merge decided X4 as proposed: an older exOS refuses a database that a newer version changed.
  - Open: the change in upmaru/macus-appliance.

## 1. Guest storage

- [x] 1.1 Add the action `exos` to `storage.sh`: read `/etc/macus-exos-state`, create, check and mount the datasets with owner, mode, reservation and quota, and record names and versions in the property of `tama-data`. Verification: storage fixtures for a new pool, an adopted pool, a second start without any change, a new provider, a removed provider whose name and version stay, an interruption after each step, a lost dataset, a lost `tama-data/exos` with its record still there, a record that cannot be read, a raised version that is on record before anything is mounted, `state_missing`, `state_unsafe`, `state_newer`, `root_state_present`, `no_space`, ext4, a file without `exos` or without `keys`, `keys` with another number than 0, and lines with a bad or repeated name. The fixture for a good file checks that `keys` is mounted at `/var/lib/tama-exos`. Each refusal leaves the calls to `zfs` that change something at zero.
- [x] 1.2 Export the pool with these mounts at a stop, and look for programs that hold them. Verification: stop fixtures with a holder in an exOS directory, with a running Incus, and with the datasets not mounted.
- [x] 1.3 Show that the storage of Incus does not depend on it. Verification: the existing storage and bootstrap fixtures pass unchanged, and `start`, `ready` and `mark-ready` make the same calls as before.

## 2. Guest helper

- [x] 2.1 Report `state`, `image_versions`, `state_versions`, `refused_providers` and `checkpoint_key` in the exOS part of health. Verification: bridge fixtures for each state and reason, the versions of the image without a seed, a version of a provider that the image no longer has, one and two refused providers with each reason, unknown names and reasons that are left out, no retry for a provider alone, a public key of the wrong size, an unreadable file, an image without the step, and a guest that stays healthy in all of them. A test in which the private file is a trap that fails when it is opened.
- [x] 2.2 After a new seed start all of exOS and not only `exos.service`, and try again every minute after a refusal that can pass. Verification: fixtures for a first seed, an unchanged seed, a retry that succeeds, one that never does, and no retry for `state_missing`, `state_unsafe`, `state_newer` and a damaged key.
- [x] 2.3 Embed the payload again. Verification: `sync-guest-payload.py --check` and the catalog check.

## 3. Host

- [x] 3.1 Accept the state versions of an image in the build report, the catalog and draft pins. Verification: catalog and Swift tests for entries with, without and with malformed versions.
- [x] 3.2 Keep the record of the state versions beside the storage identity, and raise it durably in the one place that sends a seed, before the seed leaves the Mac. Verification: store tests for the first record, a raised and an unchanged one, a dropped provider that stays, a higher version reported by the pool, an unreadable and a lost record that become unknown and later known again, a new data disk, a record from an earlier Macus, and a root without versions, which leaves the record as it is. Service tests with a guest that records the order: no seed when the write fails or the image differs from the catalog, and a stop of the daemon at each point between the commit, the record, the seed and the next health.
- [x] 3.3 Use the versions in the upgrade plan and in explicit rollback, and keep them in each backup. Restore the record together with its data copy. `add-runtime-upgrade` already has the exception in its requirements and its design. Verification: runtime tests for each scenario of “Version of the exOS state in upgrades”, “State versions recorded before exOS runs” and “Rollback of the exOS state”. They include a rollback after each stop in 3.2, two upgrades with a rollback over both, an upgrade that drops a provider with a rollback, one that brings it back, a pruned copy, an unknown record, an interrupted rollback, and a backup from before this change.
- [x] 3.4 Show that a new root gets no seed before the commit. Verification: a test with the fixture driver that sends a seed during an upgrade, is refused, and finds no exOS start in the guest.
- [x] 3.5 Texts for each reason in status and doctor. The notes in upgrade, rollback and reset name a command that does not exist yet, so they come with task 2.22 of `route-workloads-through-exos`. Verification: tests of the human and JSON output. No text contains a key or a path of the Mac.

## 4. Documentation and checks

- [x] 4.1 Update `docs/cli.md`, `docs/development.md` and `docs/server.md`: what is on the data disk, that backups contain the signing key, and what a reset deletes. The parts that need an image with exOS state are marked as not available yet.
- [x] 4.2 Run `Integration/scripts/check.sh` and strict OpenSpec validation. For each guard in 1.1, 2.1, 3.2 and 3.3, break it once and confirm that a test fails. [Evidence](evidence/task-4.2-guards.md).

## 5. Image

- [ ] 5.1 Image check in CI, in upmaru/macus-appliance: A1 to A3 are done with X1, X2 and X5. Verification: links to the passing runs. This includes the NixOS test with real ZFS and the guest scripts of a pinned Macus commit. It runs in CI and not on a Mac.
- [ ] 5.2 Pin the new image in the catalog in a separate change, after 6.1 and 6.2 pass with its draft.
- [ ] 5.3 Measure in the NixOS test how many bytes the journal and the provider files need for each kind of request and for each checkpoint, and calculate from it when the limit is reached. Verification: the numbers and the assumed use in the design. If a year does not fit, tell the owner before the switch.

## 6. Hardware test

**Needs the owner's explicit OK for each run.** On Apple Silicon, with isolated state, the draft image, and a seed and keys made for the test. Never against the owner's installation. The parts about receipts and outcomes wait until the image has a provider.

- [ ] 6.1 First start, restart and stop with a running workload. Then upgrade from today's image, and upgrade once more to a second draft with the same versions. Verification: the same public key and pool, a journal that continues over the upgrade, receipts and outcomes of a provider still there, the workload unchanged, and an orderly export at each stop.
- [ ] 6.2 Rollback without a copy, and rollback across a draft with a higher state version. An upgrade that is made to fail before its commit, and a stop of the daemon right after the seed, followed by a rollback. Verification: the state and the key after each of them as in design decision 7, exOS never started before the commit, and no older exOS ever started on converted state.
- [ ] 6.3 Fill the pool with a workload. Start a copy of the state without its data disk, and with an empty one. Verification: exOS still writes its journal in the first case, and nothing is created in the other two.
- [ ] 6.4 With task 2.22 of `route-workloads-through-exos`: the results `verified` after an upgrade, `rolled_back` after restored data and `wrong_key` after a reset. The step “Journal” of task 2.14 there covers all three, so one run is enough.
