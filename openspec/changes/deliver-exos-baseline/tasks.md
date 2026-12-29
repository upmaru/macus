# Tasks

Evidence is recorded in three separate kinds: fixtures on any Mac (1 to 3), the tests of the image in CI (upmaru/macus-appliance), and the hardware test (4). None of them counts for another.

## 0. Decision

- [ ] 0.1 The change `deliver-deployment-policy` in upmaru/exos is merged. Verification: a link to it here. If its directory or its report changed, correct this change first.
- [ ] 0.2 **Owner decision:** the six choices at the start of the design. Verification: strict OpenSpec validation after the answers are recorded.
- [ ] 0.3 Agree B1 of [design decision 10](design.md#10-task-for-upmarumacus-appliance) with upmaru/macus-appliance: the three settings of exOS. Verification: a link to the change there.

## 1. Write the baseline

- [ ] 1.1 Make the baseline from the store, with records changed only through Eventful. Verification: the document for no project, one and several, byte for byte the same for the same content. Each transition of design decision 9 and each that is not allowed. The revision for a new store, a clock that goes back, and a reported higher one. exOS's own check accepts the document, in an opt-in script like the one for the access list.
- [ ] 1.2 Check decision 2 with the real planner. Verification: opsmaru_incus plans a create with the profile of the appliance against a scripted Incus, and its effects are allowed by the baseline of 1.1. Further cases: an empty profile, a profile with another key, without limits, with a larger size, a virtual machine, a host path and another network. Each is refused for the reason that the design names.
- [ ] 1.3 List the host ID and the target in the seed. Verification: seed tests with equal and different IDs, and the guest helper's check of the seed.

## 2. Deliver it

- [ ] 2.1 Let the helper store the baseline and answer with the report. Embed the payload again. Verification: bridge fixtures for each `state`, the same bytes twice, `now` with and without a running exOS, `next-start` without a restart, a stop before each step of the write, a failed restart, a body over the limit, another peer than the Mac, no seed yet, an image without the directory, and no temporary file inside the directory.
- [ ] 2.2 Add the private route to the daemon. Verification: Swift tests for a runtime that is not ready, an upgrade, a rollback and a reset under way, and the size limit. The gateway refuses the route for every token, no MCP operation reaches it, and public health is unchanged byte for byte.
- [ ] 2.3 Send the baseline and compare it with the report. Requires 1.1. Verification: a test for each row of design decision 4, with the report fixtures of upmaru/exos, and the baseline before the seed on a new root.
- [ ] 2.4 Order of more and less. Requires 2.3. Verification: a test for each row of design decision 5, a stop of the server between any two steps, and closing a project while a request waits in another one. That request can still be approved.

## 3. What the owner chooses and sees

- [ ] 3.1 `macus mcp client images`. Requires 2.4. Verification: tests of each step of design decision 6 with a scripted catalog and Incus, a failed copy in the second of two projects, an alias of the owner, an image server that the project does not allow, a name without a container for ARM64, a version that disappears from the server, and two agents of which one may only look. The number of commands is the one in the design.
- [ ] 3.2 `macus mcp client size`. Requires 2.4. Verification: the default for a VM with 4 GiB and with 1 GiB, a value above the VM, and a VM that became smaller.
- [ ] 3.3 The check of a project's profile when the owner names it. Verification: tests of each case in design decision 2, and the shown commands run against a scripted Incus.
- [ ] 3.4 Status, doctor and the condition of the switch. Verification: human and JSON output for each row of design decision 8, a switch refused for each missing part, and no name of a project or an image in an answer to a token.
- [ ] 3.5 Describe the commands, the choices and a lost store in `docs/mcp.md`, `docs/cli.md` and `docs/server.md`. They are published with the switch. Correct what design decision 12 of `route-workloads-through-exos` says about a wider baseline.
- [ ] 3.6 Run `Integration/scripts/check.sh` and strict OpenSpec validation. For each guard in 1 to 3, break it once and confirm that a test fails.

## 4. Hardware

- [ ] 4.1 Opt-in, on isolated state, together with task 2.6 of `route-workloads-through-exos`. Requires B1 and an image with it. Verification: a first start, an image added and used by an agent, an update of it, a closed project with a request waiting in another one, a restart, and an upgrade to a new root. With the default VM, measure the free memory while one container uses all of its 2 GiB. If Incus or exOS does not keep running, correct choice 3.
