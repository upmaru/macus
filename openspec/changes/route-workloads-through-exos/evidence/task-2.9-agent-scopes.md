# Task 2.9: scopes signed for agents

Recorded on 27 December 2026. Everything ran against fixtures and an isolated store: no VM, no installed Macus and no real exOS.

`Macus.ExOS.Agent` signs for the holder of a bearer token. It reads the token, its agent client and the route from the store for each request, takes the scopes from the fixed table, and opens `exos.sock` only for a route in that table. **Nothing in Macus calls it yet.** `/mcp`, `/live`, Docker and `/1.0` take the same path as before, and the route stays `direct`, on which it signs nothing.

| Requirement | Test |
| --- | --- |
| Exact scopes of each route for each kind of token | `are exactly those of the route for each kind of token` |
| `journal.read`, approvals, policy, exec, delete and native scopes are never signed, and their routes and topics are refused | the same test, and `never include journal.read or a route only the owner may use` |
| Joins show only the caller's own executions | `for a join are those that show only the caller's own executions` |
| Nothing is signed for a revoked, replaced, removed or expired token, on the direct path, or without the store | `nothing is signed` |
| Another `target_id` opens no stream | `for another target` |
| No bearer credential has the principal `macus:owner` | `for a bearer credential with the owner's principal` |
| exOS's intake rules refuse each look-only write | `exOS refuses each write submitted with the scopes of a look-only token` |
| A submission that can wait for the owner has five minutes, everything else the time of the call | `only a submission that can wait for the owner outlives the call` |

The tests use tokens from before and after a switch, so the count of route changes from task 2.10 came first (`Macus.Store.WorkloadRoutes`, `workload_routes_test.exs`). Each guard was broken once on purpose, and a test failed each time.

## Not covered

- **The intake rules are a fixture**, written from exOS's documentation. A run against real exOS belongs to 2.14.
- **The caller has to pass on the `target_id`** that the agent named. That is part of 2.1.
- **An answer of not found** for an operation that exOS does not offer, without a submission, needs exOS's catalog in `search` and `execute` (2.1). Here exOS refuses it.
- **Only a token of an agent client can get changes, but no owner grant is written yet** (2.10). exOS refuses a change without one.
