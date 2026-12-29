# Task 2.2: activity on `/live`

Fixture evidence only. No appliance, exOS process, VM or real Incus took part. The route of every installed Macus is `direct`, where the topic does not exist.

This is the half of the task about `activity:{target}`. The two workload topics are open, because exOS has not built them yet ([its task 3.2](https://github.com/upmaru/exos/blob/91e7f0c000a3b5566ed22e5a76ca8636f7495862/openspec/changes/add-routed-workload-providers/tasks.md)).

The contract is exOS's [Read a snapshot](https://github.com/upmaru/exos/blob/91e7f0c000a3b5566ed22e5a76ca8636f7495862/docs/execution-intake.md#read-a-snapshot) and [Recover from a gap](https://github.com/upmaru/exos/blob/91e7f0c000a3b5566ed22e5a76ca8636f7495862/docs/execution-intake.md#recover-from-a-gap) at commit `91e7f0c`.

## What was built

- `Macus.ExOS.Agent` allows `GET /executions` with `executions.read`, for the caller's own principal.
- `Macus.ExOS.Executions.snapshot/2` reads every page, each with a fresh assertion. After `snapshot_expired` it starts again, at most three times in all.
- `Macus.Live.Activity` holds one view for each token. It joins exclusively after the snapshot's sequence and shows nothing before the answer to that join. After a gap it tells the subscriber `activity_gap`, discards the view and starts again.
- After a lost connection it discards the view and whatever it was reading. It reads a new snapshot only when exOS has joined the topic again, and shows nothing before that. Events that arrive meanwhile are kept, and applied if they come after the snapshot's sequence.
- `Macus.ExOS.Channels` ends a topic at a gap, so nothing can go on without a new snapshot.
- `MacusWeb.ActivityChannel` is the topic on `/live`.

Two things go beyond the text of the task:

- The view is read again every two minutes. exOS does not announce that a caller may see less or more, and [advises this](https://github.com/upmaru/exos/blob/91e7f0c000a3b5566ed22e5a76ca8636f7495862/docs/execution-intake.md). A new snapshot can already hold a stage whose event is still on its way. That event is then not shown, and a stage between two others can be skipped.
- The token and the route are checked every four seconds while the topic is joined, because a join is renewed without asking the store. The topic ends within the 5 seconds that hold for every stream.

A caller who has no execution yet and no `read_own` gets `execution_forbidden` from exOS at commit `91e7f0c`. The topic then says so and asks again, waiting at most 30 seconds, so the first execution of a new agent can show that late. From exOS's [task 2.17](https://github.com/upmaru/exos/blob/91e7f0c000a3b5566ed22e5a76ca8636f7495862/openspec/changes/add-governed-incus-providers/tasks.md) on, a caller that the policy names gets an empty list instead. The topic then shows an empty view at once, and the first execution arrives as an event. Every other caller still gets `execution_forbidden`.

## Tests

| Case | Test in `server/test/macus_web/activity_channel_test.exs` |
| --- | --- |
| Every page with its own assertion, the caller's principal, one scope, and the join after the sequence | "is every page of the snapshot, and then each event once" |
| A transition committed while the snapshot is read | "has a transition that is committed while the snapshot is read exactly once" |
| An event that a newer snapshot already holds | "is not shown again" |
| A topic that exOS does not join, while it answers snapshots | "nothing is shown while the topic is not joined" |
| A gap at the join, while joined, and during recovery | "a gap" |
| `snapshot_expired` between two pages, and the bound | "that expired between two pages", "that keeps expiring" |
| Another caller's executions | "never has an execution of another caller" |
| A grant that shows less | "is replaced now and then" |
| exOS stops and starts again | "a restart of exOS shows" |
| An execution that exOS stops showing during the outage | "that exOS stopped showing meanwhile does not come back" |
| Events while the snapshot after an outage is read | "an event during the new snapshot is shown once" |
| Another interruption while that snapshot, or a refresh, is read | "another one during the new snapshot", "during a refresh" |
| The direct route, other tokens and targets, a certificate alone | "access" |
| A revoked token and the way back to the direct route | "ends with the route", "ends with the token" |

`server/test/macus/exos/snapshot_test.exs` has the answers that are not pages of one snapshot. `server/test/macus_web/live_socket_test.exs` compares the topic with one that does not exist, over a real socket on the direct route. `server/test/macus_web/live_traffic_test.exs` sends client events to the joined topic, like to every other channel: each is refused, and exOS receives nothing.

**Zero submissions.** The fixture records every HTTP request. In every recovery only `GET /executions` and the WebSocket upgrades reached it, every page and join was signed with `executions.read` alone, and no assertion was used twice.

Each guard was broken once on purpose, and a test failed each time.

## Still missing

- **The two workload topics**, until exOS has them.
- **An appliance.** The snapshot, a journal gap and a restart are [tested with a real exOS core](real-exos-activity-gap.md) from source, with a scripted Incus. Task 2.6 covers the appliance and the real Incus.
- **A caller without `read_own`.** Neither the fixture nor that test shows that exOS keeps its own executions from one.
- **Approvals.** A caller of this topic signs no `approvals.decide`, so exOS sends none. The owner's view is task 2.11.
- **A client.** No app or command joins the topic yet.
