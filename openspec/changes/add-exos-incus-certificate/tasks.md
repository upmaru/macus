# Tasks

Evidence is recorded in three separate kinds: fixtures on any Mac (1 to 4), the tests of the image in CI with a real Incus (5, in upmaru/macus-appliance), and the hardware test (6). None of them counts for another. IDs with E and P are tasks of upmaru/exos and upmaru/macus-appliance. [Design decision 11](design.md#11-which-repository-does-what) describes them.

## 0. Decision

- [ ] 0.1 **Owner decision:** the nine choices at the start of the design. Verification: strict OpenSpec validation after the answers are recorded in the design and the requirements agree with them.
- [ ] 0.2 Agree E1 to E4 with upmaru/exos and P1 to P3 with upmaru/macus-appliance. Verification: a link here to the change in each repository.

## 1. Guest

- [ ] 1.1 Add the guest script with its checks of the pair, the entry and the listener. Verification: fixtures for each row of the tables in design decisions 3, 4 and 7, a stop after each step of the first start, a second start without any change, two runs at once, and a search of output and files for the private key. Each refusal leaves the calls that change Incus or the pair at zero.
- [ ] 1.2 Empty the list at a start and apply a list. Verification: fixtures that record the order (empty before the provider can start), a restart of exOS alone, a higher, equal and lower number, a malformed and a too long list, a missing, unrestricted, repaired, deleted and renamed project, an entry that changes between read and write, and an Incus that does not answer.
- [ ] 1.3 Replace the pair. Verification: a stop after each of the six steps, a repeated request, a request for another fingerprint, and a damaged, exchanged, expired and removed certificate as the start.
- [ ] 1.4 Take both requests in the helper on the port of the seed, check once a minute, and report `incus_access` in health. Verification: bridge fixtures for each state and reason, another peer than the Mac, an unknown path, a guest that stays healthy in all of them, and an image without the unit.
- [ ] 1.5 Embed the payload again. Verification: `sync-guest-payload.py --check` and the catalog check.

## 2. Host

- [ ] 2.1 Add the two private routes to the daemon and pass health on. Verification: Swift tests for a runtime that is not ready, an upgrade, a rollback and a reset under way, a guest without the feature, and a size over the limit.
- [ ] 2.2 Texts for each row of design decision 9 in status and doctor. Verification: tests of the human and JSON output. No text has a path of the Mac.

## 3. Server and commands

- [ ] 3.1 Add the records of lists and certificates, each with Eventful and its own table of events. Verification: tests of every transition in design decision 10 and of every one that is not allowed, an upgraded store, and a start of the VM that makes no record.
- [ ] 3.2 Send the list and compare it with health. Verification: tests of each scenario in “Agent projects delivered to the appliance”, a stop of the server before and after sending, and a store that is new while the appliance has a higher number.
- [ ] 3.3 Close projects on every route. Verification: tests of each scenario in “Closing a project to agents” with fixtures of exOS and the appliance, confirmations in both orders, a lost answer from each, an agent with changes in two projects, and the last project.
- [ ] 3.4 Add `macus exos incus-certificate replace`. Verification: tests of each scenario in “Replacing the exOS certificate”, and a refusal for every bearer token and on the gateway.
- [ ] 3.5 Use the access in `project_access` and in the conditions of the switch, and remove it from the public status. Verification: tests of the four states with each state of the appliance, a refused switch for each reason, and unchanged output on the direct route.

## 4. Documentation and checks

- [ ] 4.1 Describe the command, the reasons, what a backup contains, a lost store and the exception from post-quantum cryptography in `docs/cli.md` and `docs/server.md`. What concerns the switch is published with the switch.
- [ ] 4.2 Run `Integration/scripts/check.sh` and strict OpenSpec validation. For each guard in 1.1 to 1.4, 3.2 and 3.3, break it once and confirm that a test fails.

## 5. Image

- [ ] 5.1 E1 to E3 and P1 to P3 are done. Verification: links to the passing runs.
- [ ] 5.2 Pin the new image in the catalog in a separate change, after 6 passes with its draft.
- [ ] 5.3 With a real Incus in the NixOS test: a restricted certificate without a project reads and changes nothing in any project. Taking a project off holds for the next request. A create that was accepted before is followed to its end after it. The listener answers only on its own address, and not to an instance on the bridge or on the VM's network address. A container can publish port 8443. A copy between two Incus servers still works. A list with a deleted or renamed project behaves as in the design. Verification: the test itself. If one of these is different, correct the design first.

## 6. Hardware test

**Needs the owner's explicit OK for each run.** On Apple Silicon, with isolated state, the draft image, and a seed and keys made for the test. Never against the owner's installation.

- [ ] 6.1 First start, restart, upgrade, and rollback without a copy. Verification: the same fingerprint after each, an empty list before the first message of each start, and one read through exOS in an open project.
- [ ] 6.2 Close a project while a create runs and another one waits for approval. Verification: exactly one new instance, its real result in exOS, and a refused read there. An instance that was there before keeps running.
- [ ] 6.3 Restore a backup from before a project was closed, and one from before the certificate was replaced. Reset the runtime last. Verification: no access to the closed project at any time, no access with the replaced certificate, and a new pair after the reset.
- [ ] 6.4 From the Mac, try the port of the listener through the port relay and on the address of the VM. Verification: Incus answers neither.
