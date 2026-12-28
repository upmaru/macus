# Task 2.21: the owner's switch and rollback

Recorded on 28 December 2026 with fixtures and isolated stores. No VM, no installed Macus and no real exOS was used. The allowed switch was tested only with a test setting that replaces the conditions. No release sets it.

**On every Macus of today the switch is refused.** The test runs with an exOS fixture that answers and with projects named, and six things are still missing: the reader key, exOS's instance reads, the owner's approvals, a verified journal checkpoint, live data from exOS and the app's new texts.

| Case | Result | Tests |
| --- | --- | --- |
| Switch refused | Every reason is named. The route, its count and a running call are untouched | `refuses the switch on every Macus of today, whatever is in place`, `refuses the switch without projects`, `theSwitchIsRefusedWithEveryReason` |
| Long command at the switch | Ends on the direct path. exOS never sees it | `lets a running command end on its path before the switch` |
| The same, over the time | Its process is gone before the change. The agent learns that it may have taken effect | `ends a command that takes too long, and says that it may have run` |
| New request during a change | Refused with nothing run. Host operations run | the first of these two, and `from ... to ..., a running request ends on its path and none begins` for both changes |
| Waiting create at a rollback | Never sent to the direct path, also when the agent asks again | `never sends a waiting create to the other path` |
| Tokens from before each change | None gains anything, over a switch, a rollback and a second switch | `gives no token more than it had, at any change` |
| Server or gate stops during a change, both ways | The earlier path with its count. The change can be repeated and survives a restart | `a server that stops in a change from ... to ... has made none`, `when the gate fails, the requests that it admitted end too` |
| Activity topic of an agent | Ends before a rollback and does not come back | `ends before the owner's rollback, and does not come back` |
| Rollback without exOS | Works | `a rollback works without exOS` |
| Not confirmed, also when another command was faster | Nothing changes | `changes nothing without the owner's confirmation`, `aRouteThatChangesMeanwhileIsNotChangedWithoutConfirmation` |
| Rollback while a switch waits or still checks its conditions | The switch is cancelled and never comes. Its command says so. The rollback says so if the switch waited, and otherwise that an unfinished one will not go on | `keeps agents direct after a rollback, also when a switch still waited`, `... still checked`, `a rollback cancels a switch that waits, and it never comes`, `aRollbackCancelsASwitchThatStillWaits`, `theOwnerConfirmsTheSwitchAndTheRollback` |
| Switch while a rollback waits | Refused | `a switch does not cancel a rollback`, `aRollbackUnderWayIsShownAndRefusesOthers` |
| Search whose tool was chosen before a change | Searches the path that holds when it is admitted | `a search takes the path that agents have when it is admitted` |
| Command interrupted, or its answer lost | The change goes on. The command does not say that nothing changed | `a change goes on when the owner's command is gone`, `aLostAnswerToTheSwitchIsNotReportedAsUnchanged` |

The server tests are in `route_gate_test.exs`, `mcp_exos_test.exs` and `activity_channel_test.exs`, those of the command in `MCPClientTests.swift`. They wait for events. The times that calls get are set to zero or to an hour, so no result depends on a short time.

Each rule was also broken once, to see a test fail: 29 in the server and 9 in the command. Two of them were not noticed at first, a rollback that depends on the conditions of the switch and a call whose own process is not counted. Both have a test now.

## Not covered

- The six missing parts. The tasks that build them add their checks.
- A real exOS and a real switch (2.6, 2.14).
- The help text and `docs/mcp.md` do not name the command.
