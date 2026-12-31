# Task 2.4 — The order of more and less

The checks use fixtures: isolated stores, an appliance behind the daemon's socket that is a test program, and a copy of exOS's policy rules. The two are joined: the baseline that the first one has in force is the one of the second. The policy code of exOS from source checks the documents in an opt-in script. No installation, VM, appliance or running exOS is involved, and no released appliance takes a baseline.

## How it works

- `Macus.ExOS.AgentAccess` records what the owner grants document in exOS names (`Macus.Store.OwnerDocument`). `Macus.Store.ExOSBaselines` keeps in the baseline what that document still names, or everything if a document of Macus can still arrive.
- Something new gets into the owner grants only while exOS uses the last baseline that Macus made.
- With each document that Macus sends it records which approver entries in it are its own (`Macus.Store.PolicyChange`). Only these go when a project closes.
- The hold of task 2.3 is gone.

## Design decision 5

All in [`baseline_order_test.exs`](../../../../server/test/macus/exos/baseline_order_test.exs). Each row runs without a stop, with a stop of the server and its store before every step, and with a new start of the VM and exOS before every step, on a new root before each delivery.

| Row | Cases | Order that the test sees |
| --- | --- | --- |
| More | Another project, another version of an agreed image, a larger VM | Baseline, then the owner grants |
| Less | A project closed, an image removed, a smaller VM, a VM with fewer CPUs only | Owner grants, then the baseline |
| Both | A version that is replaced | Baseline with the old and the new, owner grants, baseline without the old |

Each row also runs with a lost answer: a baseline that arrived without an answer, one that did not arrive, and an owner grants document that was taken without an answer, taken with a 503, or held and delivered later.

**After every step** no entry in exOS goes beyond the baseline, Macus has never sent a document that exOS would refuse for that, and the agent has its token, its agreement and its changes in the other project, where a create can still be approved. That check found a fault while this was written: a new version of an image went into the owner grants before the baseline had it.

## Further cases

| Case | Result |
| --- | --- |
| A project is closed while a request waits in another one | The owner stays approver there at each step. |
| The VM starts again before exOS has confirmed: a closed project, a removed image, a smaller VM, a replaced version | The baseline still has it. The agent keeps its changes elsewhere. |
| A grant of the owner names the closed project, then only the `approvers` do | The project stays in the baseline and closed to agents. exOS goes on taking documents of Macus. The control answer names `grants/mine` and `approvers/0`. After the correction the baseline gets shorter. The same for an image and a limit. |
| A project opened again while a baseline without it is on its way | Its owner grants wait for the next baseline. The same for an image. |
| exOS refuses the last baseline | The earlier one goes on to count, and what it had can still leave in order. |
| A data disk from before a project was closed | Macus knows its own document by the hash and takes its entry out. The baseline does not get longer. |
| 256 names | What is closing counts first, and a new project waits for its place. |
| Both processes run | One change comes to its end without waiting for an interval. |

## While a baseline is on its way

| Case | Result |
| --- | --- |
| The owner agrees to an agent's changes, and exOS reads the baseline during the command | The same command issues the token. An agent that is removed meanwhile loses its access at once. |
| exOS does not read it in time | The command ends with `policy_baseline_pending` and says to try again. No token, no open agreement, and nothing comes into force later. The same command works then. |
| The project is in no baseline yet | The command wakes the delivery and waits. Both processes run in this test. |
| Another project of an agent, and reads | `waiting` in the owner's status, no failure in the log, also after exOS refused an earlier document. Then `working`. |
| The baseline in force, or a refused one, does not allow it | `policy_outside_baseline`, also while another project still waits. |

## The approver entries of Macus

| Case | Result |
| --- | --- |
| Macus sent the document | Its entry for the closed project goes, once. All others stay. The same if the next document would be too large. |
| Another document, also with the same entry | Every entry stays, and the control answer names those with the project. |
| The owner's entry already covers the project | Macus adds none. |
| A lost store | All entries count as the owner's. exOS takes no document of Macus until the owner corrects the entry or opens the project again. Both ways are tested. |

## The records

[`exos_baselines_test.exs`](../../../../server/test/macus/store/exos_baselines_test.exs) has each step of the graphs and each combination that is none, the values that cannot change, and a store from before this change: its documents stay and have no entry of Macus. The record of a baseline now has the names of its projects, because a closed one can have to stay. Events and logs have none.

## The policy code of exOS

[`check-exos-policy.exs`](../../../../Integration/scripts/check-exos-policy.exs) ran with exOS [`6cee675`](https://github.com/upmaru/exos/tree/6cee675d91adbf1120f44fd5c574fa36fde3e0e1): 12 tests, no failure.

- `approvers` and `operator_readers` that fit are taken. With another project, target, principal or operation, exOS names the entry and the field.
- After a project is closed, each document fits the baseline of its step. The order the other way round does not. A create in the other project can be approved at each step.

The script calls exOS's containment check. That its store answers a finding with `policy_outside_baseline` was read in the source, and not run.

## Results

- The whole server suite, in eight parts: 1830 tests, no failure, 1 skipped, and 9 excluded because they need the source of exOS.
- 53 guards were broken one at a time, and a test failed each time. Eight of them needed a further or stricter test first.
- Format, compilation with warnings as errors and strict OpenSpec validation pass. No Swift or Python code changed.

## Repeat with local dependencies

```sh
cd server
MIX_ENV=test HEX_OFFLINE=1 mix test --warnings-as-errors test/macus/exos/baseline_order_test.exs \
  test/macus/exos/baseline_delivery_test.exs test/macus/exos/agent_access_test.exs \
  test/macus/store/exos_baselines_test.exs
MIX_ENV=test HEX_OFFLINE=1 mix run --no-start ../Integration/scripts/check-exos-policy.exs /path/to/exos
```

## Still open

- **Task B1 and 4.1:** nothing of this was seen with a real exOS.
- **Task 2.5:** an entry that goes too far is not narrowed yet. The access of the agent ends as before.
- **Task 3.1:** nothing names images in an agreement yet. Until then an agreement only loses versions.
- **Task 3.4:** what the owner reads. Until then `GET /control/exos` and `macus runtime status --json` have the entry, and the text for people does not. With a lost store, the entry in the way is not named there either.
