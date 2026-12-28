# Task 1.8: activity after exOS removed journal entries

Fixture evidence only. No appliance, exOS process, VM or real Incus took part, and nothing in the application starts this client yet.

The contract is exOS's [Recover from a gap](https://github.com/upmaru/exos/blob/c6efe4060fba3aaa768596c371eb07a16bcd3e7a/docs/execution-intake.md#recover-from-a-gap). `Macus.ExOS.Channels` now keeps `pruned_through`, tells its subscribers `{:gap, pruned_through}`, and joins again after that sequence with a new assertion.

| Case | Test in `server/test/macus/exos/channels_test.exs`, "entries that exOS removed" |
| --- | --- |
| Refused join | "before the cursor of a join" |
| Cursor equal to `pruned_through`, which is not a gap | "exactly up to the cursor" |
| Push on a joined topic with a cursor, and several subscribers | "while joined with a cursor" |
| Push on a joined topic without a cursor, then a lost connection | "while joined without a cursor" |
| A second gap during recovery | "once more during the recovery" |
| A push of an unknown name, which is delivered and moves the cursor | "after a push of an unknown name" |
| A gap without a later position, which ends the topic | "are not recovered from without a later position" |

**Zero submissions.** The fixture records every HTTP request. In the recovery tests that keep their connection, the WebSocket upgrade is the only one. There, every join is signed with `executions.read` alone, under an assertion used once.

The fixture answers and pushes the error in the form that the contract shows. It is a model of exOS, not exOS.

## Still missing

- **The snapshot.** exOS has served [`GET /executions`](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/docs/execution-intake.md#read-a-snapshot) since. Macus does not read it yet (task 2.2). Until then recovery replays the events after the cut, which contain each retained execution from its start. A topic joined without a cursor still shows nothing from before its join.
- **The view.** Macus builds none from activity yet. The `/live` relay of task 2.2 must discard its view on `{:gap, _}` and pass the gap on to its subscriber.
- **A real exOS.** Task 2.6 covers a journal gap with the real exOS, without a repeated submission.
