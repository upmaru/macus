# Task 1.8: activity after exOS removed journal entries

Fixture evidence only. No appliance, exOS process, VM or real Incus took part.

The contract is exOS's [Recover from a gap](https://github.com/upmaru/exos/blob/c6efe4060fba3aaa768596c371eb07a16bcd3e7a/docs/execution-intake.md#recover-from-a-gap). `Macus.ExOS.Channels` keeps `pruned_through`, tells its subscribers `{:gap, pruned_through}` and ends the topic. It does not join again by itself. Until task 2.2 it did, after `pruned_through`. Now a subscriber reads a new snapshot and subscribes after its sequence ([evidence](task-2.2-activity.md)).

| Case | Test in `server/test/macus/exos/channels_test.exs`, "entries that exOS removed" |
| --- | --- |
| Refused join | "before the cursor of a join" |
| Cursor equal to `pruned_through`, which is not a gap | "exactly up to the cursor" |
| Push on a joined topic, and several subscribers | "while joined" |
| A gap that names no valid sequence, an earlier one or a later one, while another topic stays joined | "leave the other topics and the connection alone" |

A second gap during recovery is tested where the recovery is now, in `server/test/macus_web/activity_channel_test.exs`.

**Zero submissions.** The fixture records every HTTP request. In these tests the WebSocket upgrades are the only ones. Every join is signed with `executions.read` alone, under an assertion used once.

The fixture answers and pushes the error in the form that the contract shows. It is a model of exOS, not exOS.

## Still missing

The snapshot and the view, which this file listed here, are there since task 2.2.

- **An appliance.** A real exOS core from source is [tested](real-exos-activity-gap.md), with a scripted Incus. Task 2.6 covers the appliance and the real Incus.
