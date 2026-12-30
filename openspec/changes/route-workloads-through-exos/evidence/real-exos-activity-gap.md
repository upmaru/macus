# Activity after a journal gap, with a real exOS core

The last open part of [upmaru/exos#70](https://github.com/upmaru/exos/issues/70): a gateway that lost part of the activity history reads an authorized snapshot, goes on after its sequence, and never submits a create again. Until now each side was tested against fixtures of the other ([task 1.8](task-1.8-activity-gap.md), [task 2.2](task-2.2-activity.md)).

Both sides run from source on one Mac. No image, VM, appliance or download took part, **and no real Incus**: exOS's own scripted Incus answers and counts what arrives.

- exOS core and its packaged `exos-incus` provider at [`46302a8`](https://github.com/upmaru/exos/tree/46302a888da961c11227879c415d04584e010f59)
- Macus server from `develop` at [`35ff9e6`](https://github.com/upmaru/macus/tree/35ff9e683598a9beaabe9f0e7deec0225c64bb5e), with only test files added

```sh
sh Integration/scripts/check-real-exos.sh EXOS_CHECKOUT
```

This is opt-in and not part of `check.sh` or CI. A run takes about seven minutes, because one case waits for more than five. The tests have real time limits, so other heavy work on the Mac makes them fail.

## What is real

| Part | In this test |
| --- | --- |
| exOS core | Its own code, production configuration, SQLite journal, policy check, admission, WebSocket and Unix socket |
| `exos-incus` | The packaged provider in its own BEAM |
| Macus | `/mcp`, the agent grants of `Macus.ExOS.AgentAccess`, `Macus.ExOS.Client` and `Channels`, `Macus.Live.Activity`, and the channel of `/live` with a test socket |
| Keys and state | Made by each test in its own temporary directory |

## Cases

Each case has one create, which an agent asks for once on `/mcp`. All are in `server/test/macus_web/activity_real_exos_test.exs`.

| Case | What Macus does | Test |
| --- | --- | --- |
| The cursor is below the cut, while disconnected | `activity_gap`, a new snapshot, then the events after it | "a cut beyond the cursor" |
| Exactly at the cut | No gap | "a cut exactly at the cursor" |
| Above the cut | No gap | "a cut before the cursor" |
| Cut while joined, everything read | No gap. The join is renewed twice after the cut | "when Macus has read everything" |
| Cut while joined, the stream is behind | exOS pushes `gap`. Macus discards the view that it showed and reads a new one | "before Macus has read all of it" |
| Cut between two pages of a snapshot | `snapshot_expired`. Macus starts again and shows nothing of the first page | "a cut between two pages" |
| The create is approved and starts while the snapshot after a gap is read | The view has the stage as of its sequence, and the change follows once | "a change that is committed" |
| exOS restarts between two pages of the snapshot after a gap | Macus recovers, and the create that was running ends as succeeded | "exOS restarts" |
| The cut takes the finished create itself | A view without it, and no new submission. When the agent repeats its call, exOS answers `dispatch_conflict` | "a cut that takes the create itself" |

## What is counted

- **One create at exOS.** Every request on the socket between Macus and exOS is kept. Exactly one carries the create, whatever the answer. The number of submissions equals the number of calls that the test made.
- **One create at the scripted Incus**, in every case.
- **No loss and no repetition.** After the last complete view, what the subscriber got is compared with exOS's own `GET /activity`: the same executions, stages and sequences, in the same order.
- **Nobody else.** Another agent works in every case. Its entries cause no gap, and none of its executions appears.

## The cut

The test cuts with exOS's own code: `ExOS.Journal.Retention.sweep/0`, `propose_cut/1`, an acknowledgement signed with Macus's key, and `prune_entries/3`. **Today only an internal call can do this.** In exOS no route or timer proposes a cut, and Macus has no code that acknowledges one. The test signs what exOS documents, so it does not show how Macus will check a cut before it agrees.

## Broken on purpose

Each change was made in Macus alone, seen to fail, and taken back.

| Broken | What failed |
| --- | --- |
| After a gap, join after `pruned_through` without a new snapshot | The four cases with a gap. The two without one passed |
| Submit the create twice | "when Macus has read everything", at the count of what reached exOS |
| Give up at `snapshot_expired` | "a cut between two pages" |

## Differences from an installed appliance

- **Incus is scripted.** Nothing is created.
- **The router is a stand-in** (`Macus.TestSupport.ExOSPassage`), not `exos-router`. It asks core for admission as the router does and passes on the headers that core answers. The vsock relay and the guest helper are not involved.
- **Shorter times.** exOS's clock skew is 0.5 seconds and its age limits are set for each cut. The joins of Macus live 8 seconds. The five minutes for which Macus signs a create are unchanged.
- **Set without a packaged setting:** the policy mode with a baseline, and the host's entry that allows creates.
- **The test acts for the owner.** It names the owner as approver (task 2.20) and signs the approval (task 2.11), because Macus does neither yet.
- **It signs most of the reads itself.** Macus signs each submission of an agent that may ask for changes for five minutes, and exOS removes nothing that could still be delivered.
- **A stream that is behind** is made by suspending exOS's channel process after its join.

## Still missing

Task 2.6 covers the appliance: the real Incus and router, a VM, and a restart of exOS there.
