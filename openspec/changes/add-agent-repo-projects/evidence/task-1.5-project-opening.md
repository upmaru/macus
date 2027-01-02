# Task 1.5 — Open, join, leave and close a project

The checks use fixtures that are joined: isolated stores, a scripted Incus, a test program for the certificate, an appliance behind the daemon's socket, and a copy of exOS's policy rules. The policy code of exOS from source checks the documents in an opt-in script. No installation, VM, real Incus, running exOS or real agent is involved.

**No installed Macus opens a project yet.** Nothing but a test calls the functions that carry out an answer, because the owner's commands are task 3.1. The switch to exOS stays refused with `project_requests`.

| Part | Source |
| --- | --- |
| opsmaru_incus | 0.2.15, as in the lock file. The first run was with 0.2.13 |
| Policy code of exOS, only in the opt-in policy check | [`586100d`](https://github.com/upmaru/exos/tree/586100dc919c1d1cfad1faee212d5cdcdb571a4a). The first run was with [`7649a5f`](https://github.com/upmaru/exos/tree/7649a5fc4378ba329d46af54f590a2266b63d7e8) |

## How it works

`Macus.Access.Opening` is one process. At each look it makes what is missing in Incus and goes at most one step further. Each step is in the store (`agent_projects.step`), and only that lets the next document have the project:

| Recorded | What was there before | Who may name the project then |
| --- | --- | --- |
| `opening` | The owner's yes | Nobody |
| `made` | The project in Incus | The list for the certificate |
| `covered` | A fresh report of the VM: the present list, and the project covered | The baseline, then the owner grants |
| `active` | The same once more, the baseline in force, and exOS has confirmed an agent for it | Everybody, and Macus sends creates for it |

The processes that send the three documents did not change. They read their projects from `Macus.Access.Projects.list/1`.

## The verification of the task

All in [`opening_test.exs`](../../../../server/test/macus/access/opening_test.exs), where nothing else is named. Every step there is one look of one process that runs only for it.

**After every step** nothing in exOS goes beyond the baseline, a create in another project is allowed and the owner can approve it, exOS allows none in the new project before the certificate was recorded as covering it, no document that Macus ever sent gives the project to an agent without the owner's yes, and the entries of the second agent are the same byte for byte.

| Check | Coverage |
| --- | --- |
| An ended access | It gets the revision that exOS confirmed after an earlier document without an answer. That one was taken, or it arrived later and was too old. Before that the agent gets no new access to the name, also not by opening a closed project again. |
| A stop between any two steps | The server with its store, exOS, and the VM with a new root, before each step, in the order of the design and in the opposite one. The server also before and after each of the 13 requests to Incus. A lost answer to each of the three documents. Each ends with the open project and with one request of the agent. |
| No create before the certificate covers it | A new start of the VM after exOS has confirmed the access: the opening waits for the new report. Until the project is `active`, Macus does not send a create for it ([`mcp_exos_test.exs`](../../../../server/test/macus_web/mcp_exos_test.exs)). |
| Two openings at once | For two agents and for one. One that cannot be made does not hold up the other. |
| An opening while another project closes | With a stop of the server and of the VM too. |
| A data disk from before the opening | After it was finished, nothing is made again. The status of the certificate names the project. The owner closes and opens it again. If the disk comes back before the end, the opening makes it again, because the owner's yes still counts. |
| The policy code of exOS | [`check-exos-policy.exs`](../../../../Integration/scripts/check-exos-policy.exs): each step of an opening, alone and while another project closes, is a pair of documents that exOS takes. The opposite order is refused. A create that waits elsewhere can be approved at each step. One in the new project can be approved only at the last step, and only for its agent. |

**The size of the disk.** With opsmaru_incus 0.2.13 the last check had to add it by hand, because that version does not state it. It was repeated on 2027-01-02 with 0.2.15 and exOS [`586100d`](https://github.com/upmaru/exos/tree/586100dc919c1d1cfad1faee212d5cdcdb571a4a), and uses the size that the planner states. In the unit tests the copy of the policy rules decides only about agent, operation and project.

## Further cases

| Case | Result |
| --- | --- |
| Somebody else's project has the name | It is not touched. The opening ends, the agent's request waits again, and the owner gets another name. The same for another number. |
| The same after Macus had made the project | The opening stays and says so. |
| The owner cancels, or the agent is removed | After each of the first 14 steps. The owner grants, the baseline and the list lose the project before Incus does. What somebody put into it stays. |
| The only token of the agent expires | The opening is cancelled. With a second agent it goes on. |
| Another agent joins and leaves | Only its own entry in the owner grants changes. |
| The direct path | Everything but the owner grants is made. The switch brings those. |
| All processes together | They come to the end by themselves after the owner's yes. |
| A data disk of another Mac | Incus is not asked, and nothing is made. |
| Logs | No address and no name, also if the store goes away in the middle. |

The steps, the names and the reasons for an end are in [`project_records_test.exs`](../../../../server/test/macus/store/project_records_test.exs), the report of the certificate in [`access_test.exs`](../../../../server/test/macus/incus/access_test.exs).

Each of 29 guards was broken once, and a test failed each time. Three had no test at first. A fourth condition could never decide anything and was removed.

## Repeat with local dependencies

From `server`, with a trusted checkout of exOS:

```sh
export MIX_ENV=test HEX_OFFLINE=1
mix test --warnings-as-errors test/macus/access/opening_test.exs
mix run --no-start ../Integration/scripts/check-exos-policy.exs /path/to/exos
```

## Still open

- **Task 3.1:** the owner's commands, with the confirmation of a person before each that gives an agent more. They call `Macus.Access.Opening`. After that `project_requests` in the switch becomes a check.
- **On the direct path** an agent cannot make a request. If the name is taken there, only `Opening.status/1` shows it, which no command prints yet.
- **Task 4.1:** a real Incus, VM and exOS.
