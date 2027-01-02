# Tasks

Three kinds of evidence are kept apart: fixtures on any Mac (1 to 3), the real policy code of exOS in an opt-in test, and hardware (4). None counts for another.

| Needed for | Tasks |
| --- | --- |
| **The first version** | 0.1 to 0.3, 1.1 to 1.5, 2.1, 2.2, 3.1, 3.2, 4.1 |
| Turning automatic approval on | 4.1 has passed, and then 4.2 |

**At the same time:** 1.1 and 1.2 need nothing of each other. After 1.1, these three touch different files: 1.3 (Incus), 1.4 (the operation for agents) and 2.1 (decisions). 1.5 joins 1.2, 1.3 and the order of `deliver-exos-baseline`.

## 0. Decision

- [ ] 0.1 **Owner decision:** the seven choices at the start of the design. Verification: strict validation after the answers are recorded.
- [ ] 0.2 `record-journal-namespaces` and `add-approved-normals` in upmaru/exos are merged. Verification: links to them here. If a field changed, correct this change first.
- [x] 0.3 Tasks 2.3 and 2.4 of [`deliver-exos-baseline`](../deliver-exos-baseline/tasks.md) and 2.4 of [`add-exos-incus-certificate`](../add-exos-incus-certificate/tasks.md) are done. Verification: links to them.
  - The baseline: [2.3](../deliver-exos-baseline/evidence/task-2.3-baseline-send.md) and [2.4](../deliver-exos-baseline/evidence/task-2.4-order.md). Closing projects: [2.4](../add-exos-incus-certificate/tasks.md), with the tests in [`closing_test.exs`](../../../server/test/macus/access/closing_test.exs). All on fixtures.

## 1. Projects

- [x] 1.1 Add the records of design decision 8, with 64 projects. Requires task 0.4 of [`deliver-exos-baseline`](../deliver-exos-baseline/tasks.md), which changes the same modules. Verification: each transition and each that is not allowed, each rule that the database keeps, two answers at once to one request, a request that expires at the moment of the answer, and an agent that is removed while it waits. The revision of a project goes up as design decision 8 says, and for nothing else. An upgraded store keeps its projects, and none of its agents gets one by itself. **Each grant has only the agent's own projects,** as the table in design decision 8 says. Tests with two agents that have different projects: one is connected again, gets a new token with the same, with more and with less access, has its reads written again after exOS lost its policy, and goes through a rollback and another switch. Each time it has its own projects and none of the other's. An agent with active access gets another project, and the earlier ones work all the time. An agreement without a project, and the first project after it. An agent that is removed and added again has none. `macus mcp client list` shows each agent's own projects, as text and as JSON. The switch is refused without this.
  - [Evidence](evidence/task-1.1-project-records.md). Only the code part of 0.4 was needed. Nothing offers a request or opens a project yet.
- [x] 1.2 Read addresses and make names. Verification: a table with each row of design decision 5, names of 63 and 64 characters, every reserved name, and a hundred addresses that shorten to the same name. A test with random input finds no name that Incus refuses, by the rules of its source. An input with a password appears in no answer, log, record or crash report.
  - `Macus.Access.Source` and `Macus.Incus.Project.Name`, with `access/source_test.exs` and `incus/project/name_test.exs`.
  - A refused input gives one of five fixed words, no log and no exception. The answer to an agent and the record of a request do not exist yet, so 1.4 repeats this test with both.
  - Stricter than decision 2, so that a repository has one address: `.`, `..` and an empty part are refused, also in a host, and every `.git` at the end goes.
- [ ] 1.3 Make a project in Incus. Requires 1.1. Verification: a scripted Incus with a stop before and after each request, a project of the same name without the mark and with another number, an image that cannot be added, and a cancelled opening with and without an instance in it. The planner of opsmaru_incus accepts a create in it, and the baseline allows its effects.
  - [Evidence](evidence/task-1.3-project-in-incus.md). `Macus.Incus.Project` is built. All but the last check passed. **Missing: the disk.** The locked opsmaru_incus 0.2.13 does not state the size of the disk of a create, so the baseline refuses each create for that alone. With a release that states it, the test of the made project fails at that line. It then has to show that the baseline allows everything.
- [x] 1.4 Offer `macus_project_request`. Requires 1.1 and 1.2. Verification: each answer, the same call many times and at once, a fourth waiting request, a denied address again, a project of another agent, which the answer does not reveal, and an agent that may only look, has an old token or uses the direct path. No token of any kind reaches an answer of the owner. A create without a project names the operation.
  - A bare token such as `ghp_…` reads as a folder name, and Macus cannot tell. So the description of `macus_project_request` has to tell agents to send only the address or the name of the folder, never a token or a link.
  - [Evidence](evidence/task-1.4-project-request.md). No installed agent is offered it, because the switch to exOS is refused. It now also needs `project_requests`, which 3.1 replaces with a check.
- [x] 1.5 Open, join, leave and close, in the order of design decision 4. Requires 1.2, 1.3 and 0.3. Verification: an ended access has the revision of the owner grants that exOS confirmed, also if an earlier document got no answer and a later one was confirmed, and no new access of this agent to a project of this name begins before that. Further a stop of the server, of exOS and of the VM between any two steps, each followed by the finished opening without a second question. A create in another project waits all the time and can be approved afterwards. No create is admitted before the certificate covers the project. Two openings at once. An opening while another project closes. Another agent gets nothing in any of these, and its entries in the owner grants stay the same byte for byte. A data disk from before an opening makes nothing again without the owner. An opt-in test with the policy code of exOS shows the same.
  - [Evidence](evidence/task-1.5-project-opening.md), on fixtures and with the policy code of exOS. No installed Macus opens a project yet, because no command gives the owner's answer before 3.1. What 1.3 still misses, the disk of a create, is open there.

## 2. Decisions about creates

- [ ] 2.1 Show the comparison and send the three choices. Requires task 2.11 of `route-workloads-through-exos`. Verification: a preview for each reason of exOS, each choice, `normal_changed`, `normal_not_possible`, a changed total, and an address and an image name with control characters. The new normal is shown in full before it is sent.
- [ ] 2.2 `macus mcp project normal` and `automatic`, and the history of one project. Requires 2.1 and 1.5, and tasks 2.4 and 2.5 of [`allow-app-agent-requests`](../allow-app-agent-requests/tasks.md) for a larger normal. Verification: a smaller and a withdrawn normal without a confirmation, a larger one that is confirmed and one that is not, and one that somebody else changed. `automatic on` changes nothing and says why as long as the baseline has `always`. The history names a normal and never a person for what it approved. The history asks for the target and the namespace together, and shows no entry of the same name on another target. Macus's check of the journal refuses a filtered page.

## 3. The owner's commands and texts

- [ ] 3.1 Requires tasks 2.4 and 2.5 of [`allow-app-agent-requests`](../allow-app-agent-requests/tasks.md), for everything that gives an agent more. The commands of design decision 9, `docs/cli.md`, `docs/mcp.md` and `docs/server.md`, published with the switch. State that the address is a claim, that projects share a network, and that agents cannot delete. The `--json` form for the app is section 3 of [`allow-app-agent-requests`](../allow-app-agent-requests/tasks.md). Run `Integration/scripts/check.sh` and strict OpenSpec validation. For each guard in 1 and 2, break it once and confirm that a test fails.
  - With it, replace `project_requests` in `Macus.ExOS.Switch` with a check. Until then an agent could ask and nobody could answer. `Macus.Access.Opening` has the functions that the commands call, and `status/1` for what is not finished.
  - Decision 4 says that the switch no longer needs a project, and `Macus.ExOS.Switch` still asks for one (`agent_projects`). One of the two has to change before the switch is published.
- [ ] 3.2 Limit `macus mcp client projects` to projects that the owner made. Requires 1.1. Verification: with projects of both kinds open, the command with names, with `--none` and over the control socket directly closes none that Macus made, also one that was opened between two calls. With the name of one that Macus made, it changes nothing. `macus mcp project close` closes exactly the named one.

## 4. Hardware

- [ ] 4.1 Opt-in, on isolated state, with a real agent, together with task 4.1 of `deliver-exos-baseline`. Automatic approval is off. Verification: an agent asks for a project for its repository, the owner approves, and the agent makes containers inside and above its normal, over the total and over the limits of the VM. A second agent joins. Check that Incus accepts each setting of the project and that the certificate can use it. For each create, record what would have run without a question and what the owner did. None that the owner denied would have run. Incus and exOS keep running with all memory of the limits in use.
- [ ] 4.2 Only after 4.1 has passed, and with the owner's yes: write `normal` in the baseline and offer `automatic on`. Verification: a create inside the normal runs without a question in a project where it is on, asks in one where it is off, and asks again after `off`.
