# Task 2.5 — A narrower entry instead of an ended access

The checks use fixtures: isolated stores, an appliance behind the daemon's socket that is a test program, and a copy of exOS's policy rules. A restored data disk is an earlier owner grants document that this program has again. The policy code of exOS from source checks the entries in an opt-in script. No installation, VM, appliance or running exOS is involved.

## How it works

- `Macus.ExOS.OwnerGrants.standing/5` compares the entries of an agent with its agreement, its projects, the images and the VM in the store, and with the baseline. It says that they may stay, that a narrower one takes their place, or that the access is lost.
- The document with the narrower entry gives this agent nothing more. What the owner gave to it since comes with the next one, at once.
- `Macus.ExOS.OwnerGrantsDelivery` first records in which projects exOS really has the agreement (the event `see`). So Macus signs nothing for an agent with a closed project there until exOS has confirmed.
- `Macus.Store.ExOSBaselines.outside/0` says which entries of the owner go beyond the baseline. The text in status is task 3.4.

## A data disk from before

All in [`baseline_order_test.exs`](../../../../server/test/macus/exos/baseline_order_test.exs).

| Restored from before | The agent has afterwards |
| --- | --- |
| A project was closed | Its changes in the other project |
| An image was removed | The other image |
| An image was updated | The two newer versions and the other image |
| The VM was made smaller | The limits of the smaller VM |

- In each case the agent keeps its token and the same agreement. The owner can approve a create in the other project, the entry names only this agent, and the `principals` of the baseline are empty. The baseline stays the same, and another round finds nothing to do.
- Each case also runs while an entry of the owner keeps all of it in the baseline. Then exOS still allows the old entry, and Macus narrows it all the same.
- Each case also runs with a stop of the server and its store after each round, while the document is taken without an answer, taken with a 503, held and delivered later, or refused.
- Also tested: all changes at once in one document, something added since, another baseline on its way, and a document on its way that still has a project that the restored one lacks.

## When the access ends

The entry goes, the reads stay, nothing comes back by itself, and the same command of the owner brings the changes back.

| Case | Tested |
| --- | --- |
| No agreement in the store | A lost store |
| One for an earlier route | The route changed and changed back, and both while exOS is asked |
| No valid token | Taken back, run out, and run out while exOS is asked. Macus sends no narrower entry in between |
| No entry in exOS | The disk is from before the agreement |
| An entry of an earlier agreement with the same name | The agent was removed and added again |
| An entry that names another agent | Alone, and together with this one |
| An entry without an operation | Another one instead, and none |

## Further cases

| Case | Result |
| --- | --- |
| No project is left | The entry goes, the agreement and the token stay. The next project brings the entry back. Also with a lost and a held document |
| The disk is from before the agent got its present project | Macus makes no entry from memory. The owner agrees again for changes there. Reads come back without that |
| An agent was removed since | It goes from the document and gets nothing |
| An entry of the owner beyond the baseline | exOS refuses each document of Macus. The baseline does not get longer, no agent gets more, and Macus signs nothing for the agent with the closed project. `outside/0` names the entry with its project, image and limits, and only the rest after a part is corrected. After the correction the entry of the agent is narrowed. Also with a lost store |

## Every part of an entry

[`narrower_entry_test.exs`](../../../../server/test/macus/exos/narrower_entry_test.exs) makes each list, each limit and the approval of an entry too large, one at a time. It also generates 4,000 entries, each with an agreement, a baseline and a VM, from a new seed in each run. It checks with rules of its own that:

- each list has only what the old entry and the baseline have, the projects only those of the agent, and the operations only those of the agreement;
- each image has a name that the old entry and the agreement both have, and is a version that the owner wants now;
- no limit is higher than in the old entry, the baseline or the VM;
- the new entry fits into the baseline and is not narrowed again.

It also checks that each part was too large in more than 20 entries that were narrowed.

## The policy code of exOS

[`check-exos-policy.exs`](../../../../Integration/scripts/check-exos-policy.exs) ran with exOS [`1c0d346`](https://github.com/upmaru/exos/commit/1c0d346): 15 tests, no failure. For a closed project, a removed image, an updated image, a smaller VM and all of them, exOS's containment check names the old entry and takes the narrower one. exOS allows it for this agent and for no other.

## Results

- The whole server suite, in eight parts: 2372 tests, no failure, 1 skipped, and 9 excluded because they need the source of exOS.
- 39 guards were broken one at a time, and a test failed each time. Five of them needed a further or stricter test first. A sixth was redundant code, which is gone; another one took its place in the count.
- Format, compilation with warnings as errors and strict OpenSpec validation pass. No Swift or Python code changed.

## Repeat with local dependencies

```sh
cd server
MIX_ENV=test HEX_OFFLINE=1 mix test --warnings-as-errors test/macus/exos/narrower_entry_test.exs \
  test/macus/exos/baseline_order_test.exs test/macus/access/grants_test.exs \
  test/macus/store/owner_grants_test.exs test/macus/store/exos_baselines_test.exs
MIX_ENV=test HEX_OFFLINE=1 mix run --no-start ../Integration/scripts/check-exos-policy.exs /path/to/exos
```

## Still open

- **Task B1 and 4.1:** nothing of this was seen with a real exOS or a real restored data disk.
- **Status does not name an entry beyond the baseline yet.** `outside/0` has the fact, and nothing shows it on this branch. That comes with task 3.4. Until then task 2.5 stays open.
- **Requests while only images or limits are too much:** Macus goes on signing for the agent until exOS has confirmed the narrower entry, as after an image is removed without a restored disk. For a closed project it signs nothing. The owner still approves each create.
