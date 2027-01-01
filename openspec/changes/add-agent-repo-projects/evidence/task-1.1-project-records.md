# Task 1.1 — The projects of each agent

The checks use isolated stores, a copy of exOS's rules, scripted sockets and the policy code of exOS from source. No installation, VM, Incus, running exOS or real agent is involved. **Agents get nothing new by this. The switch to exOS stays off, and nothing offers a request or opens a project yet.**

| Part | Source |
| --- | --- |
| Policy code of exOS | [`6cee675`](https://github.com/upmaru/exos/tree/6cee675d91adbf1120f44fd5c574fa36fde3e0e1) |

| Check | Coverage |
| --- | --- |
| [`project_records_test.exs`](../../../../server/test/macus/store/project_records_test.exs), the graphs | Each combination of state and event for project, access and request. Those of design decision 8 work, and every other one is refused. |
| The same file, the database | One waiting request for each agent and address, one project for each name and address, and one access that has not ended. It keeps fixed values, counts each revision by one, and refuses a deletion and a changed event. |
| The same file, a project | It keeps number and name when it is closed and opened again. Its name never goes to another address. 64 can be open, with those still being made. The revision goes up for opening, closing, a new address and an agent that comes or goes, and for nothing else. A change with an old revision does nothing. Of two changes at once one is made. |
| The same file, a request | Two answers at once, five times: one counts. One second before it expires it can be answered, and at that moment and later it cannot. An agent that is removed while its request waits, also at the moment of the answer. An answer to something other than the owner saw is refused. |
| The same file, an access | The revision of the owner grants that ended it, and no new access before that. |
| The same file, a password | An address and an input with a password are in no log, error, event, crash report or printed record. |
| The same file, an upgrade | A store from before this keeps its projects and agreements, and none of its agents gets a project. |
| [`own_projects_test.exs`](../../../../server/test/macus/exos/own_projects_test.exs) | Two agents with different projects: connected again, a new token with the same, more and less access, reads written again after exOS lost its policy, a rollback and another switch. Each time the owner grants, the store and the answer to `list` have the agent's own projects and none of the other's. |
| The same file, another project | An agent gets one with its present token. Its access is checked before and after each request to exOS, and the earlier project works each time. The entries of the other agent stay the same. It waits alone if the baseline does not have it yet. |
| The same file, other cases | An agreement without a project, and the first project after it. An agent that is removed and added again has none. An entry that the owner wrote for several agents loses only the one that is taken out. |
| [`mcp_exos_test.exs`](../../../../server/test/macus_web/mcp_exos_test.exs) and `project_records_test.exs` | The switch is refused with `own_projects` while a grant has a project that is not its agent's own. |
| [`MCPClientTests.swift`](../../../../Tests/MacusTests/MCPClientTests.swift) | `macus mcp client list` for three agents with two, one and no project, as text and as JSON. |
| [Policy check](../../../../Integration/scripts/check-exos-policy.exs) | exOS's own code reads the owner grants of two agents and allows each its own project only, also after one of them gets another and loses the first. The entries of the other agent stay byte for byte the same. |

Each guard in the new code and in the migration was broken once, 124 changes in all, and a test failed each time.

The document of the baseline and the way it is numbered are unchanged.

## Repeat with local dependencies

From `server`, with a trusted checkout of exOS:

```sh
export MIX_ENV=test HEX_OFFLINE=1
mix test --warnings-as-errors test/macus/store test/macus/exos test/macus_web/mcp_exos_test.exs
mix run --no-start ../Integration/scripts/check-exos-policy.exs /path/to/exos
```

## Still open

- **Task 1.4:** at most three waiting requests, and none for a day after a denial. The record alone does not limit that.
- **Task 1.5:** a project that is `opening` is in no list, baseline or grant yet. An opening whose only agent was removed stays until that task cancels it.
- **Task 3.2:** `macus mcp client projects` would still close a project that Macus made. None exists yet.
- **`deliver-exos-baseline` 0.4:** the image with the renamed field, and a run against it.
