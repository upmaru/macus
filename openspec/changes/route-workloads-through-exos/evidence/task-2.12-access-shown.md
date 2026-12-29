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

## Only confirmed access

Added on 29 December 2026 for [upmaru/macus#174](https://github.com/upmaru/macus/issues/174). Before it, `add` and `list` named the agent projects as access as soon as the owner had added the agent. `project_access` now says for each project whether exOS allows it, by the policy that exOS reports.

| Case | Shown | Tests |
| --- | --- | --- |
| A grant that is late | `waiting`, and `working` once exOS has it | `only once exOS has the grant, however long that takes` |
| A grant that exOS refused | `refused`, until exOS takes one | `not after exOS refused the grant, until it takes one` |
| A policy that asks for an approval of reads | `refused` | `not where the policy asks for an approval of reads` |
| Overlapping entries, of the baseline or of the owner | `refused` in the projects of the entry that asks for an approval, and `working` in the others | `not where another entry asks for one …`, `not where the owner's own entry asks for one …` |
| One of two projects | Each project under its own state | `in one of two projects …` |
| One of the three reads missing | `refused` there | `only with all three reads` |
| No policy in force, or exOS does not show it | `refused`, or `unknown` | `only while exOS has a policy in force and says so` |
| Changes taken away with a new token | `waiting` in `add` and `list` until exOS confirms the end, then `working` | `comes from after the earlier token ended, in add and in list alike`, `addShowsTheAccessOnceTheEarlierTokenIsRevoked` |
| A server without the new fields | `unknown` after a switch, and today's text before it | `anEarlierServerWithoutTheNewFieldsStillWorks` |
| Text and JSON of each state | The sentences of design decision 12 | `onlyWhatExOSConfirmedIsShownAsAccess` |

`exactly where exOS runs all three reads, for any policy` compares `Macus.ExOS.Permitted` with a second version of exOS's rules in the fixture, for 243 combinations of overlapping grants. `is what each of the three reads finds, in every project` runs the three reads and a search through `/mcp` for four policies, and compares the answers with what the owner is told. Both use the fixture's version of the rules, which was written from exOS at `9140a3a` and is no evidence about a running exOS.

35 rules of this part were each broken once on purpose, and a test failed for each. Seven of them had no such test at first and got one.

## Not covered

- **`working` is about exOS's policy.** It does not say that its Incus provider runs or that Incus answers.
- **An approver for creates** is not checked, because Macus does not name one yet (2.20). `create` can be `working` although exOS would refuse the create for that reason.
- `docs/mcp.md` and the help text do not mention any of this before the switch.
- The app reads the new fields in 2.13. Refusing the switch while the app has only the earlier texts belongs to that task and 2.21.
