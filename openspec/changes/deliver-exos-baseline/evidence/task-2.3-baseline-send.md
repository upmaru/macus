# Task 2.3 — The server sends the baseline and compares the report

The checks use fixtures: isolated stores, and an appliance behind the daemon's socket that is a test program. Its reports are the six report fixtures of upmaru/exos with the host, hash, revision and digest of the test in them, and it judges a revision like [exOS's own code](https://github.com/upmaru/exos/blob/6cee675d91adbf1120f44fd5c574fa36fde3e0e1/lib/exos/policy/store.ex). No installation, VM, appliance or running exOS is involved.

**What agents may do is unchanged, and no released appliance takes a baseline.** Each one answers `unsupported`. Then nothing is recorded or sent, and the seed goes there as before.

## How it works

`Macus.ExOS.SeedDelivery` was there already, with its process, its interval, its waiting after failures and its comparison of the data disk's host. The baseline is one more step of it, before the seed. `Macus.ExOS.BaselineDelivery` asks and sends. `Macus.Store.ExOSBaselines` records through Eventful and decides.

## Design decision 4

All in [`baseline_delivery_test.exs`](../../../../server/test/macus/exos/baseline_delivery_test.exs).

| Case | Result |
| --- | --- |
| The store is lost | A new baseline one above the highest revision that exOS used, although that is far ahead of the clock. The projects are empty until they are named again. |
| The data disk is restored | Nothing is sent or recorded. exOS takes the present file at its start, for an empty disk and for one from before a project was closed. |
| An old store is restored, `policy_older` | The refusal is recorded with its reason. The same content goes out once with a revision above `highest_revision`, and is in force then. |
| The same, `policy_revision_conflict` | The same. Both also for a baseline that was in force before. |
| A new root | The same bytes, with the same revision and no new record. |
| The host ID changes | A baseline for the new host. While exOS has the earlier seed, `policy_wrong_target` for the earlier host and `policy_host_unknown` count as no answer. |
| An answer is lost | The state is read first. If the bytes are there, nothing is sent. If not, the same bytes go again. Without a state, nothing is sent. |

## Before the seed

| Case | Result |
| --- | --- |
| A new root | First the baseline, then the seed. exOS finds the baseline when it starts. The same again after the next new root. |
| It is not known whether the baseline is there | The seed waits, also after a stop of the server. |
| `unsupported` or refused | The seed goes. |
| The disk of another Macus | Neither is sent, and the baseline is not even asked for. |
| A lost reader key | It stops the seed and not the baseline. |

## A stop of the server

The store is stopped and started again: after a baseline was recorded and before it arrived, after it arrived and before its answer, and with a refusal. The revision stays, one record exists, and nothing is sent twice. A stop between a refusal and the next baseline records neither, because both are one transaction.

## Other answers

- **Only `state` with the right hash counts.** Six other answers to a baseline with the code 200, 400 or 503 are no success, and six unclear states send nothing. An answer 404 of an earlier daemon is `unsupported`.
- **A report** about another host, mode, format or hash, without `active`, or with a revision that is none, changes nothing. Neither does `policy_unavailable`.
- **Another refusal** is recorded once and not tried again, until the content changes or the file is gone.
- **A refusal stays when exOS stops,** because its report goes then. No report, `policy_unavailable`, and a report about other bytes or another host each send and record nothing, over several restarts of exOS and with a stop of the server. The same holds for a baseline that was in force before. The seed goes, and the refusal is not logged again. `policy_older` and `policy_revision_conflict` still lead to a higher revision once the report is back. If exOS then says `active`, the same content gets one new revision, because a refused record cannot become active, and no other after it.
- A reason that exOS does not have is recorded as `unknown`. A report that contradicts itself does not raise the revision again and again.
- **Logs and records** have no project, no image and no text of the VM. Since [task 2.4](task-2.4-order.md) the record of a baseline has its projects. Its events and the logs still have none.
- **The size of the VM** comes from its configuration. Another size gives another baseline.
- [`client_test.exs`](../../../../server/test/macus/runtime/client_test.exs) and [`runtime_test.exs`](../../../../server/test/macus_web/runtime_test.exs): the server's own client has the two requests now, and no other on that path. The gateway still answers 404 for every token.

## A changed baseline is held back

**Replaced by [task 2.4](task-2.4-order.md).** This section and the results below say what was there before it.

A baseline whose content has changed is sent only while agents are on the direct route and Macus has never sent owner grants to exOS. Otherwise nothing is sent or recorded for it. The present content still goes to a new root, and still gets a higher revision. Tests: a closed project on the route to exOS, and a new project on the direct route after owner grants.

## Results

- The whole server suite, in eight parts: 1666 tests, no failure, 1 skipped, and 9 excluded because they need the source of exOS.
- 58 guards were broken one at a time, and a test failed each time. Four of them needed a further test first.
- Format, compilation with warnings as errors and strict OpenSpec validation pass. No Swift or Python code changed.

## Repeat with local dependencies

```sh
cd server
MIX_ENV=test HEX_OFFLINE=1 mix test --warnings-as-errors test/macus/exos/baseline_delivery_test.exs \
  test/macus/exos/seed_delivery_test.exs test/macus/store/exos_baselines_test.exs \
  test/macus/runtime/client_test.exs test/macus_web/runtime_test.exs
```

## Still open

- **Task B1:** an image with the directory and exOS's settings for it. Until then nothing of this was seen with a real exOS.
- **Task 3.4:** what the owner sees. Until then a refused baseline is only in the log and the store.
