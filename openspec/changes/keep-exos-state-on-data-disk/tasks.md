# Tasks

Evidence is recorded in three separate kinds: fixtures on any Mac (1 to 4), the check of the image in CI (5.1, in upmaru/macus-appliance), and the hardware test (6). Fixtures use temporary directories and keys made for the test. None of them counts for another.

IDs with X and A are tasks of upmaru/exos and upmaru/macus-appliance. [Design decision 9](design.md#9-which-repository-does-what) describes them.

## 0. Decision

- [ ] 0.1 **Owner decision:** the choices in design decisions 5, 7 and 8: a damaged key, the reserved room and the limit, ext4, and the copy of the whole disk. Verification: strict OpenSpec validation after the answers are recorded in the design and the requirements agree with them.
- [ ] 0.2 Agree X1 to X5 with upmaru/exos and A1 to A3 with upmaru/macus-appliance. X4 reverses a decision there. Verification: a link here to the change in each repository.

## 1. Guest storage

- [ ] 1.1 Add the action `exos` to `storage.sh`: read `/etc/macus-exos-state`, create, check and mount the datasets with owner, mode, reservation and quota, and record what was created. Verification: storage fixtures for a new pool, an adopted pool, a second start without any change, a new provider, a removed provider, an interruption after each step, `state_missing`, `state_unsafe`, `root_state_present`, `no_space`, ext4, and lines in the file with a bad name, number or path. Each refusal leaves the calls to `zfs` that change something at zero.
- [ ] 1.2 Export the pool with these mounts at a stop, and look for programs that hold them. Verification: stop fixtures with a holder in an exOS directory, with a running Incus, and with the datasets not mounted.
- [ ] 1.3 Show that the storage of Incus does not depend on it. Verification: the existing storage and bootstrap fixtures pass unchanged, and `start`, `ready` and `mark-ready` make the same calls as before.

## 2. Guest helper

- [ ] 2.1 Report `state`, `state_versions` and `checkpoint_key` in the exOS part of health. Verification: bridge fixtures for each state and reason, a public key of the wrong size, an unreadable file, an image without the step, and a guest that stays healthy in all of them. A test in which the private file is a trap that fails when it is opened.
- [ ] 2.2 After a new seed start all of exOS and not only `exos.service`, and try again every minute after a refusal that can pass. Verification: fixtures for a first seed, an unchanged seed, a retry that succeeds, one that never does, and no retry for `state_missing`, `state_unsafe` and a damaged key.
- [ ] 2.3 Embed the payload again. Verification: `sync-guest-payload.py --check` and the catalog check.

## 3. Host

- [ ] 3.1 Accept the state versions of an image in the build report, the catalog and draft pins. Verification: catalog and Swift tests for entries with, without and with malformed versions.
- [ ] 3.2 Record the versions that the guest reports beside the storage identity, also when they arrive after readiness. Verification: store tests for the first record, one that arrives later, an unchanged one, an unreadable one, and a root without versions, which leaves the record as it is.
- [ ] 3.3 Use the versions in the upgrade plan and in explicit rollback, and record them in each backup. Correct the scenario “Same Incus package” of `add-runtime-upgrade`, which now has this exception. Verification: runtime tests for each scenario of “Version of the exOS state in upgrades” and “Rollback of the exOS state”, including two upgrades with a rollback over both, a pruned copy, and a backup from before this change.
- [ ] 3.4 Show that a new root gets no seed before the commit. Verification: a test with the fixture driver that sends a seed during an upgrade, is refused, and finds no exOS start in the guest.
- [ ] 3.5 Texts for each reason in status and doctor, and the notes in upgrade, rollback and reset. Verification: tests of the human and JSON output. No text contains a key or a path of the Mac.

## 4. Documentation and checks

- [ ] 4.1 Update `docs/cli.md`, `docs/development.md` and `docs/server.md`: what is on the data disk, that backups contain the signing key, and what a reset deletes.
- [ ] 4.2 Run `Integration/scripts/check.sh` and strict OpenSpec validation. For each guard in 1.1, 2.1 and 3.3, break it once and confirm that a test fails.

## 5. Image

- [ ] 5.1 Image check in CI, in upmaru/macus-appliance: A1 to A3 are done with X1, X2 and X5. Verification: links to the passing runs. This includes the NixOS test with real ZFS and the guest scripts of a pinned Macus commit. It runs in CI and not on a Mac.
- [ ] 5.2 Pin the new image in the catalog in a separate change, after 6.1 and 6.2 pass with its draft.
- [ ] 5.3 Measure in the NixOS test how many bytes the journal and the provider files need for each kind of request and for each checkpoint, and calculate from it when the limit is reached. Verification: the numbers and the assumed use in the design. If a year does not fit, tell the owner before the switch.

## 6. Hardware test

**Needs the owner's explicit OK for each run.** On Apple Silicon, with isolated state, the draft image, and a seed and keys made for the test. Never against the owner's installation. The parts about receipts and outcomes wait until the image has a provider.

- [ ] 6.1 First start, restart and stop with a running workload. Then upgrade from today's image, and upgrade once more to a second draft with the same versions. Verification: the same public key and pool, a journal that continues over the upgrade, receipts and outcomes of a provider still there, the workload unchanged, and an orderly export at each stop.
- [ ] 6.2 Rollback without a copy, and rollback across a draft with a higher state version. An upgrade that is made to fail before its commit. Verification: the state and the key after each of them as in design decision 7, and exOS never started before the commit.
- [ ] 6.3 Fill the pool with a workload. Start a copy of the state without its data disk, and with an empty one. Verification: exOS still writes its journal in the first case, and nothing is created in the other two.
- [ ] 6.4 With task 2.22 of `route-workloads-through-exos`: the results `verified` after an upgrade, `rolled_back` after restored data and `wrong_key` after a reset. This can be part of task 2.14 there.
