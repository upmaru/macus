# Tasks

Evidence is recorded in three separate kinds: fixtures on any Mac (1 and 2), the tests of the image in CI (3, in upmaru/macus-appliance), and the hardware test (4). None of them counts for another. The tests of the program itself belong to upmaru/exos.

## 0. Decision

- [x] 0.1 [`add-incus-access-program`](https://github.com/upmaru/exos/pull/130) in upmaru/exos is merged. Verification: a link to it here. If its format or its status changed, correct this change first.
  - Merged as planned: [upmaru/exos pull request 130](https://github.com/upmaru/exos/pull/130).
- [x] 0.2 **Owner decision:** the five choices at the start of the design. Verification: strict OpenSpec validation after the answers are recorded.
  - Decided by the merge of [upmaru/macus pull request 182](https://github.com/upmaru/macus/pull/182), with all five as recommended.
- [ ] 0.3 Agree P1 to P3 of [design decision 9](design.md#9-tasks-for-upmarumacus-appliance) with upmaru/macus-appliance. Verification: a link to the change there.

## 1. Way into the VM

- [x] 1.1 Let the helper hand a list to the program on the port of the seed, and report `incus_access` in health. Embed the payload again. Verification: bridge fixtures with a scripted program: the same bytes arrive, another peer than the Mac, a list over the size limit, a program that does not answer, an image without it, a guest without a seed, each state and reason, and a guest that stays healthy in all of them.
  - `ExosAccessTests` in `Integration/tests/test_exos_bridge.py`, against a scripted program. It has the requests, limits, codes and fields that upmaru/exos wrote down for task 1.5 of its change. The socket of the program itself is not built yet, so nothing ran against it.
- [x] 1.2 Add the private route to the daemon. Verification: Swift tests for a runtime that is not ready, an upgrade, a rollback and a reset under way, a guest without the feature, and a size over the limit. The gateway refuses the route.
  - `ExosIncusAccessTests.swift` and `ExosRelayTests.swift`, the latter with the real guest helper. They also cover the full report with `GET`, which is asked for anew each time, and public health, which has two known words and nothing of a marked report.
  - `runtime_test.exs` of the gateway: `GET` and `PUT` for every token, also one with all scopes. `runtime_test.exs` of the MCP operations: none of them reaches the route.

## 2. Server and commands

- [x] 2.1 Sign the list. Verification: the test vector of upmaru/exos, byte for byte, a list that the program's own check accepts, and a new start of the VM, which gives another signature and the same number.
  - `Macus.Incus.Access.List`, with `incus/access/list_test.exs` against the vector of upmaru/exos at [`9547295`](https://github.com/upmaru/exos/commit/954729571a7bc09e77f8b473e28228a9f1ae13d2). Signatures can be randomized, so the bytes before them are compared and each signature is verified.
  - `Integration/scripts/check-exos-access-list.sh` with exOS at [`3d76c74`](https://github.com/upmaru/exos/commit/3d76c7461fb823b17ed93aa04ce303e17852affa): its own code accepts the lists and the seed of Macus, also the same number for a second start. It refuses another start, another host, another key, lower numbers and the same number with other projects. This check is opt-in and not part of CI.
- [x] 2.2 Add the records of lists and certificates, each with Eventful and its own table of events. Verification: tests of every transition in design decision 8 and of every one that is not allowed, an upgraded store, and a start of the VM that makes no record.
  - `Macus.Store.ProjectList`, `Macus.Store.ExOSCertificate` and `Macus.Store.ExOSAccess`, with `exos_access_test.exs`: each of the 10 transitions with its event, and each of the 26 other steps refused without a record. The database itself refuses another value for a stored number or fingerprint, a second list that counts, a second certificate in use, and every deletion.
  - The generation goes above that of every certificate that the owner replaced. So a replacement that was recorded while the VM was off is not lost if a restored backup brings an older certificate of the same generation.
- [x] 2.3 Send the list and compare it with the full report from the daemon's private route, never with public health. Verification: tests of each scenario in “Agent projects delivered to the appliance”, no report, `absent` and an error of the daemon, of which none changes a record, a stop of the server before and after sending, a store that is new while the VM has higher numbers, and a certificate that is lost, comes back and is revoked.
  - `Macus.Incus.Access.Delivery`, with `incus/access/delivery_test.exs`: each scenario by its name, and the other cases of this task. It starts only if the source of the seed is configured. A release configures it since task 2.18 of [`route-workloads-through-exos`](../route-workloads-through-exos/tasks.md), and then nothing is asked, recorded or sent before the host of the data disk is compared.
  - The tests use a stand-in for the VM, `AccessProgram`, written after the code of upmaru/exos. It is no evidence for that code. The program's own check accepts the lists, as in 2.1.
  - `Macus.Store.ExOSReplacement` has the request for another certificate while the VM names none (decision 5), with tests of its 4 transitions and of the 5 other steps. The command itself belongs to 2.5.
- [x] 2.4 Close projects on every route. Verification: tests of each scenario in “Closing a project to agents” with fixtures of exOS and the VM, confirmations in both orders, a lost answer from each, an agent with changes in two projects, and the last project.
  - `Macus.Access.Closing` and `macus mcp client projects`, also with `--none`. `closing_test.exs` has the confirmations in both orders, a lost answer from each, the VM off and the last project. `mcp_exos_test.exs` has what the agent gets, with a create at each stage. `owner_grants_delivery_test.exs` has an agent with changes in two projects.
  - Incus counts as confirmed only as design decision 3 says, not by the number of the list alone. Both test files have the reply of exOS while Incus does not answer it.
  - A grant that loses a project stays in its state. The event `narrow` records it after exOS has confirmed, so the agreement to the other projects stays.
  - exOS and the VM are stand-ins, written after the code of upmaru/exos. They are no evidence for that code. What becomes of a create in the real exOS belongs to the hardware test.
  - exOS does not learn the end of a create that runs at the closing. Its test with a real Incus found that, and design decision 3 is corrected. The command says where to look for the instance.
  - The command is not in the help and not in `docs/mcp.md` yet. Both are published with the switch, with what becomes of a running create.
- [x] 2.5 Add `macus exos incus-certificate replace`, the texts of design decision 7, the state in `project_access`, and the condition of the switch. Verification: tests of each scenario in “Replacing the exOS certificate” and “Access of exOS to Incus shown”, human and JSON output for each row of the table, a refusal for every bearer token and on the gateway, and unchanged output on the direct route. Describe command, reasons, what a backup contains and a lost store in `docs/cli.md` and `docs/server.md`. What concerns the switch is published with the switch.
  - `incus/access_test.exs` checks the owner routes, direct output, the reported reasons, a damaged replacement and a restart before Incus confirms removal. `ExosCertificateTests.swift` checks the human and JSON forms and that an unverified disk gets no confirmation prompt.
  - `incus/access_test.exs` also checks a project listed as both covered and skipped, a missing or unknown revision, and a dropped list after closing a project. The switch waits for the full current list. An unchanged project can still work on the earlier list.
  - `exos_access_test.exs` checks restoring both lost and replaced certificates after 64 others. Repeated reports do not change the generation, and each return needs a fresh confirmed revocation. `incus/access/delivery_test.exs` checks an unknown or foreign host, a verified host with a lost reader key, and warning times and in-flight reports across a gap in host verification.
  - `mcp_exos_test.exs` checks the policy and certificate together for each project and the switch. `runtime_test.exs` and `gateway_test.exs` check that bearer tokens and the public gateway cannot reach the owner routes.
  - The listener conflict text omits the address because the report contains none. The guides mark the command as unavailable until release. The command stays out of help until the switch.
  - All checks use fixtures. They do not establish appliance or hardware acceptance.
- [ ] 2.6 Run `Integration/scripts/check.sh` and strict OpenSpec validation. For each guard in 1.1, 1.2, 2.3 and 2.4, break it once and confirm that a test fails.

## 3. Image

- [ ] 3.1 P1 to P3 are done. Verification: links to the passing runs.
- [ ] 3.2 In the test of the image: the listener answers only on its own address, and not to an instance on the bridge or on the VM's network address. An address that was set before stays. A container can publish port 8443. A copy between two Incus servers still works. The certificate is the same after a restart and an upgrade, and covers nothing before the first list of each start. Verification: the test itself. If one of these is different, correct the design first.
- [ ] 3.3 Pin the new image in the catalog in a separate change, after 4 passes with its draft.

## 4. Hardware test

**Needs the owner's explicit OK for each run.** On Apple Silicon, with isolated state, the draft image, and a seed and keys made for the test. Never against the owner's installation.

- [ ] 4.1 First start, restart, upgrade, and rollback without a copy. Verification: the same fingerprint after each, no project before the first list of each start, and one read through exOS in an open project.
- [ ] 4.2 Close a project while a create with a start runs and another one waits for approval. Verification: exactly one new instance, which is started, `indeterminate` in exOS if the create ended after the closing, and a refused read there. An instance that was there before keeps running.
- [ ] 4.3 Restore a backup from before a project was closed, and one from before the certificate was replaced. Reset the runtime last. Verification: no access to the closed project at any time, the old certificate is replaced before it covers a project, and a new one after the reset.
- [ ] 4.4 From the Mac, try the port of the listener through the port relay and on the address of the VM. Verification: Incus answers neither.
