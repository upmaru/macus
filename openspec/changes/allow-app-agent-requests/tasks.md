# Tasks

Fixtures (1 to 3) and the test with the real app (4) are different evidence. None counts for the other.

| Task | Waits for |
| --- | --- |
| 1.1 | The owner's merge of this plan |
| 1.3 | The owner |
| 2.1 | 1.1 and 1.4 of [`add-agent-repo-projects`](../add-agent-repo-projects/tasks.md) |
| 2.2 | 2.1, 2.20 and the reading part of 2.11 of [`route-workloads-through-exos`](../route-workloads-through-exos/tasks.md), and exOS on the target |
| 2.3 | 1.3, and a person at a Mac |
| 2.4 | 1.3 |
| 2.5 | 2.3 and 2.4 |
| 3.1 | 1.1 and 2.5. 2.11 and 2.19 of `route-workloads-through-exos`, 1.4 and 2.1 of `add-agent-repo-projects` |
| 3.2 | 1.1 and 2.5. 1.5 and 3.1 of `add-agent-repo-projects` |
| 3.5 | 2.5 |
| 3.3 | 2.2 of `add-agent-repo-projects`. The amounts wait for exOS, the rest does not |
| 4.1 | All of 2 and 3, and an app that has these screens |

2.1, 3.1 and 3.2 touch different files and can be built at the same time. So can 2.3 and 2.4.

The approvals of `route-workloads-through-exos` 2.11 and the owner's commands of `add-agent-repo-projects` 3.1 wait for 2.5 too, also without the app. Reading and denying do not.

## 1. Rules

- [x] 1.1 Apply the texts of the design to `AGENTS.md` and `openspec/config.yaml`, with the owner's explicit yes to the words. Verification: both name the same actions as decision 2, start, stop, restart and the creation of an instance keep their limits, and strict OpenSpec validation passes.
- [ ] 1.2 Ask upmaru/exos to add the amounts of design decision 7 to its change `add-approved-normals`, in task 1.4 there. Verification: a link to the merged change. If its form differs, correct decision 7 here.
- [ ] 1.3 **Owner decision:** the five choices at the start of the design. Verification: the answers are recorded there with their date and where the owner gave them, each requirement that differs is corrected, and strict OpenSpec validation passes.
- [ ] 1.4 Tell upmaru/opsmaru-desktop what changes for `add-macus-project-approvals`: no question of its own for Touch ID, the result `not_confirmed` wherever a confirmation is needed, which includes connecting an agent and the app's enrollment, the command that sets it up, and the installation, number and revision of a project. Verification: a link to the merged change there.

## 2. The topic and the confirmation

- [ ] 2.1 Server: the topic `agent-requests` with `workload_route`, the projects and the requests for projects. Verification: tests of the first state, a request that arrives, is answered, expires and is withdrawn, a project that opens step by step and closes, a restarted observer, a full queue, and both routes. Each project has its installation, number and revision. The revision goes up for each row of design decision 8 that says so, and for no other. A project of the owner's own that was closed and named again has another number, and one of Macus that was opened again has the same number and a higher revision. A join with a certificate of either scope, with a token of an agent and with a token issued by hand with every scope is refused before anything is read. A search of every payload for an address and a folder as they were sent, with capital letters and an underscore, and for a marker in a description finds none. The project has the name that Macus gives it. Client events are refused.
- [ ] 2.2 Server: the requests for containers in the topic. Verification: tests with fixtures in the form of exOS: a request that waits, is answered here or elsewhere, expires, and ends by a restart of exOS, a gap in the activity, and exOS without an answer, while the requests for projects stay. Exactly the scopes of design decision 4 are signed, only while somebody is joined, and one read serves two of them. No request for content is ever sent. An entry without a namespace shows no invented project.
- [ ] 2.3 Trial on a Mac, opt-in, with a person who answers, and before 2.5: a small program outside the product that makes a key with `kSecAccessControlUserPresence` in the Secure Enclave and signs a text. It uses a folder of its own and nothing of an installed Macus. Verification: one recorded result for each assumption of the design, with the hardware and the version of macOS: ad-hoc signed and signed again as an update would be, with Touch ID, without it and with the lid closed, canceled, left alone, ended with `invalidate`, over SSH, from a launchd job, with a locked screen, through Screen Sharing and as a child of an app. What was not tried is named. Correct the design where a result differs. A result with a fake does not count here.
- [ ] 2.4 Server: the store ID, the revision of a project, the statement, the record of a confirmation and the check. Verification: fixtures with keys made by the test, and none of them in a release. Accepted: the right signature, once. Refused, with nothing changed and nothing sent: another key, one changed byte in each field of the statement, a signature for another installation, an expired one, one used before, two at once, and one from before a restart. A public key in a file that belongs to the user, in a folder that others can write, behind a link, with two keys, or missing. For each row of design decision 10, a stop of the server before and after each write and before and after the answer of exOS, with at most one decision sent. The graph of the record is exactly the one of the design, and each change has its event. A search of the store, events, logs, access log and errors for markers in an address, a container name, a digest, a statement and a signature finds none.
- [ ] 2.5 CLI: `macus confirmation setup` and `status`, and the question before a yes, behind a small protocol that tests replace. Verification: with a fake for macOS, tests of yes, cancel, no answer, not possible and not set up, a statement that differs from what was shown or from an argument, for which no question comes, and a lost connection before and after the signature. The text of the question has the action, the agent and the project and nothing else from an agent. The command with `sudo` names no program that the owner's account can write. A key that somebody exchanged before that command is found. `macus doctor` names each problem of the key. The server package has no framework of macOS for this, and `macus` links no UI framework.

## 3. The commands

- [ ] 3.1 CLI and server: `requests`, `approve` and `deny` with `--json` for both kinds, as design decisions 2 and 3 say. Verification: tests of each result, a missing `--plan` or `--revision`, a `--plan` of another request, a changed normal, a denial with the ID alone, also of a request whose preview cannot be opened, another agent that joined meanwhile, an answer from elsewhere, a lost answer with exactly one decision sent to exOS, a yes that is canceled, not answered and not possible, a request from before its project was opened again, and a run without a terminal that never waits for input. No detail and no normal stands in an argument, a log, an error or the access log. The scenarios of “Opening sealed content for the owner” hold for `--json` too.
- [ ] 3.2 CLI and server: `list`, `open`, `add`, `remove`, `address` and `close` with `--json`, and with the number and revision of design decision 8. Verification: tests of each result and of an answer that is not confirmed, for each command a missing, an older and a foreign number or revision that changes nothing, a project that was removed and replaced under the same name between the reading and the change, one that was closed and opened again, a new address in between, another installation, and a second reading of an unchanged project after which the change still works, 64 projects, a refused address that is not repeated, a project that the owner made, and one that is gone from Incus.
- [ ] 3.3 CLI and server: how requests ended, in `list PROJECT --json`, with the amounts of a refused one if exOS has them. Verification: tests with and without amounts, and that Macus works out none. A `capacity` in another form is left out and does not hide the entry. No answer to an agent has `left`.
- [ ] 3.4 `docs/cli.md`, `docs/server.md` and `docs/mcp.md`: the topic with its credential, the commands, how to set up the confirmation, how to answer without the app, what works over SSH, and what to do with a lost key. Name each limit of design decision 11 in plain words, and what to do for a real wall. No guide says that an agent can never approve its own request without these limits. Break each guard in 2 and 3 once and confirm that a test fails. Run `Integration/scripts/check.sh` and strict OpenSpec validation.
- [ ] 3.5 Server and CLI: the confirmation for an agent that gets changes allowed, for a normal that becomes larger, and for what choice 4 names. The switch of agents to exOS is refused without a usable key. Verification: tests of each row of the table in design decision 9, on both routes, before and after the setup. Everything in its right column works without a key, without a screen and with a missing file. Before the setup, `macus mcp client add` on the direct route does what it does today.
- [ ] 3.6 An agent that tries, with synthetic requests on isolated state. A process under the same account uses the commands, the control socket, `/live`, `/mcp` and every kind of token to approve its own request for a project, for a container and with a new normal, to join another project, and to get changes allowed. Verification: no request is approved and nothing is given to anybody without the signature of the test's owner. The same process can deny and withdraw. The record says that this is evidence for Macus's own ways in and not for the limits of design decision 11.

## 4. With the app

- [ ] 4.1 Opt-in, on isolated state and only with the owner's explicit OK, with the pinned pair of app and Macus. Verification: a request for a project and one for a container from their arrival to their end, each answered in the app, one denied, one canceled at the question of macOS and one that ends by its time. The same two kinds once more in a terminal, with the app closed. Over SSH a yes is refused and a no works. `macus` runs only after a press. The details are in no log or file of the app or Macus. Record hardware, revisions and results, redacted.

## 5. Archive

- [ ] 5.1 Archive after `allow-app-instance-creation` and `add-first-run-onboarding`, and check that the archived requirements hold every exception that other changes added.
