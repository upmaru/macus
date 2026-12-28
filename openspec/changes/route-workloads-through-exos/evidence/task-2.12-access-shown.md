# Task 2.12: the access an agent has now

Recorded on 28 December 2026 with fixtures and an isolated store. No VM, no installed Macus and no real exOS was used.

**Before a switch nothing changes in the text output.** The JSON output of `macus mcp client add` and `list` has two more fields, `workload_route` and `agreement_needed`. Nothing in Macus changes the route yet, so an installed Macus shows nothing else.

| State | Shown | Tests |
| --- | --- | --- |
| Before a switch | Today's text, byte for byte. The expected text also matched the command from before this change | `beforeASwitchTheTextIsTodaysAndTheJSONHasTwoMoreFields` |
| Through exOS, look only or changes | The agent projects, what the agent can do or ask for, and the approval within 5 minutes | `afterASwitchTheAccessThroughExOSIsShown` |
| Changes not agreed again | Look only, and the command | `whatTheOwnerHasToKnowAfterARouteChangeIsShown` |
| exOS has not confirmed the end of an earlier access | No access to instances until it does | the same test |
| The token's time is over | No access to instances, also before the store marks it as expired | the same test, and `of a token whose time is over is no access, before the store marks it` |
| exOS does not answer | Said once for all agents | the same test |
| From before a rollback | No access to instances, and the command | the same test |

The server decides with the same function that lets a `/mcp` call through (`Macus.Store.WorkloadRoutes.path/1`). Its tests are in `agent_access_test.exs`, "what the owner is shown". On the direct route it does not contact exOS. After a switch it reads `GET /policy` for the owner who runs the command, for at most 2 seconds.

## Not covered

- `docs/mcp.md` and the help text do not mention any of this before the switch.
- The app reads the new fields in 2.13. Refusing the switch while the app has only the earlier texts belongs to that task and 2.21.
