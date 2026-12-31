# Tasks

Fixtures (1 to 3) and the test with the real app (4) are different evidence. None counts for the other.

| Task | Waits for |
| --- | --- |
| 1.1 | The owner's merge of this plan |
| 2.1 | 1.1 and 1.4 of [`add-agent-repo-projects`](../add-agent-repo-projects/tasks.md) |
| 2.2 | 2.1, 2.20 and the reading part of 2.11 of [`route-workloads-through-exos`](../route-workloads-through-exos/tasks.md), and exOS on the target |
| 3.1 | 1.1. 2.11 and 2.19 of `route-workloads-through-exos`, 1.4 and 2.1 of `add-agent-repo-projects` |
| 3.2 | 1.1. 1.5 and 3.1 of `add-agent-repo-projects` |
| 3.3 | 2.2 of `add-agent-repo-projects`. The amounts wait for exOS, the rest does not |
| 4.1 | All of 2 and 3, and an app that has these screens |

2.1, 3.1 and 3.2 touch different files and can be built at the same time.

## 1. Rules

- [x] 1.1 Apply the texts of the design to `AGENTS.md` and `openspec/config.yaml`, with the owner's explicit yes to the words. Verification: both name the same actions as decision 2, start, stop, restart and the creation of an instance keep their limits, and strict OpenSpec validation passes.
- [ ] 1.2 Ask upmaru/exos to add the amounts of design decision 7 to its change `add-approved-normals`, in task 1.4 there. Verification: a link to the merged change. If its form differs, correct decision 7 here.

## 2. The topic

- [ ] 2.1 Server: the topic `agent-requests` with `workload_route`, the projects and the requests for projects. Verification: tests of the first state, a request that arrives, is answered, expires and is withdrawn, a project that opens step by step and closes, a restarted observer, a full queue, and both routes. A join with a certificate of either scope, with a token of an agent and with a token issued by hand with every scope is refused before anything is read. A search of every payload for an address and a folder as they were sent, with capital letters and an underscore, and for a marker in a description finds none. The project has the name that Macus gives it. Client events are refused.
- [ ] 2.2 Server: the requests for containers in the topic. Verification: tests with fixtures in the form of exOS: a request that waits, is answered here or elsewhere, expires, and ends by a restart of exOS, a gap in the activity, and exOS without an answer, while the requests for projects stay. Exactly the scopes of design decision 4 are signed, only while somebody is joined, and one read serves two of them. No request for content is ever sent. An entry without a namespace shows no invented project.

## 3. The commands

- [ ] 3.1 CLI and server: `requests`, `approve` and `deny` with `--json` for both kinds, as design decisions 2 and 3 say. Verification: tests of each result, a missing `--plan` or `--revision`, a `--plan` of another request, a changed normal, a denial with the ID alone, also of a request whose preview cannot be opened, another agent that joined meanwhile, an answer from elsewhere, a lost answer with exactly one decision sent to exOS, and a run without a terminal that never waits for input. No detail and no normal stands in an argument, a log, an error or the access log. The scenarios of “Opening sealed content for the owner” hold for `--json` too.
- [ ] 3.2 CLI and server: `list`, `open`, `add`, `remove`, `address` and `close` with `--json`. Verification: tests of each result and of an answer that is not confirmed, 64 projects, a refused address that is not repeated, a project that the owner made, and one that is gone from Incus.
- [ ] 3.3 CLI and server: how requests ended, in `list PROJECT --json`, with the amounts of a refused one if exOS has them. Verification: tests with and without amounts, and that Macus works out none. A `capacity` in another form is left out and does not hide the entry. No answer to an agent has `left`.
- [ ] 3.4 `docs/cli.md`, `docs/server.md` and `docs/mcp.md`: the topic with its credential, the commands, and what Touch ID in the app does and does not protect against. Say plainly that an agent with a shell as the owner on this Mac, such as a coding agent in a terminal, can run `macus mcp project approve` itself, also for its own request, and that Touch ID in the app does not change that. No guide says that an agent can never approve its own request without this limit. Break each guard in 2 and 3 once and confirm that a test fails. Run `Integration/scripts/check.sh` and strict OpenSpec validation.

## 4. With the app

- [ ] 4.1 Opt-in, on isolated state and only with the owner's explicit OK, with the pinned pair of app and Macus. Verification: a request for a project and one for a container from their arrival to their end, each answered in the app, one denied and one that ends by its time. `macus` runs only after a press. The details are in no log or file of the app or Macus. Record hardware, revisions and results, redacted.

## 5. Archive

- [ ] 5.1 Archive after `allow-app-instance-creation` and `add-first-run-onboarding`, and check that the archived requirements hold every exception that other changes added.
