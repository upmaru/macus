# Tasks

Evidence is recorded in three separate kinds: fixtures on any Mac (1 to 3), the tests of the image in CI (upmaru/macus-appliance), and the hardware test (4). None of them counts for another.

**All tasks here are needed for the first version.** 1.1 to 1.3, 2.1 and 2.2 touch different files and can run at the same time. 2.3, 2.4 and 2.5 follow each other. 3.1 and 3.3 can run beside each other after 2.4.

## 0. Decision

- [ ] 0.1 The changes `deliver-deployment-policy` and `add-approved-normals` in upmaru/exos are merged. The second one has the field `capacity` and the limit for the disk. Verification: links to them here. If the directory, the report or a field changed, correct this change first.
  - The plans of both are merged ([exOS #139](https://github.com/upmaru/exos/pull/139)). So is the code for the field `namespaces` ([#141](https://github.com/upmaru/exos/pull/141)), the file and the report ([#144](https://github.com/upmaru/exos/pull/144)), a new file while exOS runs ([#147](https://github.com/upmaru/exos/pull/147)), and `capacity` with the limit for the disk ([#153](https://github.com/upmaru/exos/pull/153)). At exOS [`6cee675`](https://github.com/upmaru/exos/tree/6cee675d91adbf1120f44fd5c574fa36fde3e0e1) the directory, the report and the fields are those of this change. Both changes still have open tasks there.
- [x] 0.2 **Owner decision:** the five choices at the start of the design. Verification: strict OpenSpec validation after the answers are recorded. The owner accepted all five as recommended on 2026-12-30 by merging [upmaru/macus#186](https://github.com/upmaru/macus/pull/186).
- [ ] 0.3 Agree B1 of [design decision 10](design.md#10-task-for-upmarumacus-appliance) with upmaru/macus-appliance: the three settings of exOS. Verification: a link to the change there.
- [ ] 0.4 The policy field `projects` is renamed to `namespaces`, first in exOS and then in Macus: the owner grants that Macus writes, and the policy that it reads from exOS. Each is a code change of its own. The one in Macus comes with an image that has the exOS with the new name, because exOS refuses the old one and Macus would not understand its answer. Verification: links to both here. Fixtures of the owner grants that this exOS accepts, and none with the old name. The signed list for the Incus access program is unchanged byte for byte.
  - [Macus fixtures and the exOS policy check](evidence/task-0.4-policy-namespaces.md) passed. The matching image and the real-core recovery run are pending.

## 1. Write the baseline

- [x] 1.1 Make the baseline from the store, with records changed only through Eventful. Requires 0.4. Verification: the document for no project, one and several, byte for byte the same for the same content. Each transition of design decision 9 and each that is not allowed. The revision for a new store, a clock that goes back, and a reported higher one. exOS's own check accepts the document, in an opt-in script like the one for the access list.
  - [Evidence](evidence/task-1.1-baseline-document.md). Only the code part of 0.4 was needed. Nothing sends the document yet.
- [x] 1.2 Check decision 2 with the real planner. Verification: opsmaru_incus plans a create with the profile of the appliance against a scripted Incus, and its effects are allowed by the baseline of 1.1. Further cases: an empty profile, a profile with another key, without limits, with a larger size, a virtual machine, a host path and another network. Each is refused for the reason that the design names. The size of the disk is in the effects, from the profile and from the request. This part needs the release of opsmaru_incus with it.
  - [Evidence](evidence/task-1.2-planned-creates.md), with opsmaru_incus 0.2.15 and the policy code of exOS. exOS makes its own plans and needs that release too, which 4.1 shows.
- [x] 1.3 List the host ID and the target in the seed. Verification: seed tests with equal and different IDs, and the guest helper's check of the seed.
  - [Evidence](evidence/task-2.1-baseline-delivery.md#task-13). The server already listed both. New is the check in the helper.

## 2. Deliver it

- [x] 2.1 Let the helper store the baseline and answer with the report. Embed the payload again. Verification: bridge fixtures for each `state`, the same bytes twice, owner and mode of the file, a stop before each step of the write, a body over the limit, another peer than the Mac, no seed yet, an image without the directory. exOS keeps its process through every write.
  - [Evidence](evidence/task-2.1-baseline-delivery.md#task-21), on fixtures. No exOS ran. No image has the directory before B1.
- [x] 2.2 Add the private route to the daemon. Verification: Swift tests for a runtime that is not ready, an upgrade, a rollback and a reset under way, and the size limit. The gateway refuses the route for every token, no MCP operation reaches it, and public health is unchanged byte for byte.
  - [Evidence](evidence/task-2.1-baseline-delivery.md#task-22).
- [x] 2.3 Send the baseline and compare it with the report. Requires 1.1. Verification: a test for each row of design decision 4, with the report fixtures of upmaru/exos, and the baseline before the seed on a new root.
  - [Evidence](evidence/task-2.3-baseline-send.md), on fixtures. No image takes a baseline before B1.
- [x] 2.4 Order of more and less. Requires 2.3 and task 2.4 of `add-exos-incus-certificate`. Verification: a test for each row of design decision 5, and a stop of the server between any two steps. Further cases:
  - [Evidence](evidence/task-2.4-order.md), on fixtures and with the policy code of exOS. The text of the status for people comes with 3.4.
  - It replaces the hold of 2.3 (`Macus.Store.ExOSBaselines.reconcile/3`).
  - A project is closed while a request waits in another one. That request can still be approved.
  - The VM starts again before exOS has confirmed the narrower owner grants, once for a closed project, once for a removed image, once for a smaller VM and once for a version that is replaced. The agent keeps its changes in the other projects each time.
  - Another entry in the owner's document names the closed project, then only its `approvers` do. The project stays in the baseline, exOS goes on taking documents of Macus, and status names the entry. After the entry is corrected, the baseline gets shorter.
  - An opt-in test with the policy code of exOS shows the same for `approvers` and `operator_readers`: a document with an entry beyond the baseline is refused with `policy_outside_baseline`, and one that fits is taken.
  - **The approver entries that Macus writes itself.** Since task 2.20 of [`route-workloads-through-exos`](../route-workloads-through-exos/tasks.md) Macus names `macus:owner` as approver for each agent project, and it takes no approver entry away. By the rule of design decision 5 a closed project would then stay in the baseline for good. Decided in [design decision 5](design.md#the-approver-entries-of-macus): Macus records with each document that it sends which entries in it are its own, and takes only those out.
- [x] 2.5 Narrow an entry instead of ending the access. Requires 2.4. Verification: a data disk from before a project was closed, an image was removed or updated, and the VM was made smaller. The agent keeps its token and its changes in the other projects, and exOS has the narrower entry afterwards, which names this agent although the `principals` of the baseline are empty. The same if the baseline still allows what is too much. A test that tries every part of an entry shows that the new one never has a project, an image name or a higher limit that the old entry or the agreement does not have. The access ends, and the owner has to agree again, without the agreement in the store, with one for an earlier route, without a valid token, without an entry in exOS, with one that names another agent, and without one of its operations. If no project is left, the entry goes and the agreement stays. An entry of the owner beyond the baseline does not make the baseline longer, and status names it.
  - [Evidence](evidence/task-2.5-narrower-entries.md), on fixtures and with the policy code of exOS. Status and doctor name an entry of the owner beyond the baseline since [3.4](evidence/task-3.4-status.md#design-decision-8).

## 3. What the owner chooses and sees

- [x] 3.1 `macus mcp client images`, with a reader of the catalog that does not use opsmaru_incus. Requires 2.4. Verification: the reader against a scripted HTTPS server: a certificate that is not valid, a redirect to another server, an answer that is too long, too slow or not a catalog. No module of the reader refers to opsmaru_incus, so stage 3 of `route-workloads-through-exos` can remove it. Tests of each step of design decision 6 with a scripted catalog and Incus, no connection to the image server without one of these commands, a failure in the second of two projects, the file of an image that is there once for three projects, an alias of the owner, an image server that the project does not allow, a name without a container for ARM64, a version that disappears from the server, and two agents of which one may only look. The number of commands is the one in the design.
  - [Evidence](evidence/task-3.1-images.md), on fixtures. Nothing connected to the real image server or a real Incus. The command is not in the help before 3.5.
- [x] 3.2 The limits of the VM in the baseline and in the status. Requires 1.1. Verification: the numbers for a VM in its default setting, for one with 1 CPU and 1 GiB, for a larger one, and for one that became smaller than what its containers have.
  - [Evidence](evidence/task-3.2-limits.md), on fixtures.
- [x] 3.3 The check of a project's profile when the owner names it. Verification: tests of each case in design decision 2, and the shown commands run against a scripted Incus.
  - [Evidence](evidence/task-3.3-profile-check.md), on fixtures. The planned creates were repeated with opsmaru_incus 0.2.15, which states the size of the disk. Status and doctor come with 3.4.
- [x] 3.4 Status, doctor and the condition of the switch. Verification: human and JSON output for each row of design decision 8, a switch refused for each missing part, no name of a project or an image in an answer to a token, and a project that Macus is still opening and that the certificate does not cover. The VM can have left it out at the step `made`, or can have started again at the step `covered`. The status has to show this as a problem, and never as `ready` or `working`.
  - [Evidence](evidence/task-3.4-status.md), on fixtures. The help and the docs come with 3.5.
- [ ] 3.5 Describe the commands, the choices and a lost store in `docs/mcp.md`, `docs/cli.md` and `docs/server.md`. They are published with the switch. Correct what design decision 12 of `route-workloads-through-exos` says about a wider baseline.
- [ ] 3.6 Run `Integration/scripts/check.sh` and strict OpenSpec validation. For each guard in 1 to 3, break it once and confirm that a test fails.

## 4. Hardware

- [ ] 4.1 Opt-in, on isolated state, together with task 2.6 of `route-workloads-through-exos`. Requires B1 and an image with it. Verification: a first start, an image added and used by an agent, an update of it, a project opened and one closed with a request waiting in another one, a restart, a data disk from before the closing, and an upgrade to a new root. With the VM in its default setting, measure the free memory while containers use all 3 GiB, once with Docker running beside them. Measure also the disk of three projects with the same image. If Incus or exOS does not keep running, correct choice 3.
