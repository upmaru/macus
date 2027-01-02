# Tasks 1.1 and 1.2 — The baseline from the store, and planned creates

The checks use isolated stores, the planner of opsmaru_incus against a scripted Incus, and the policy code of exOS from source. No installation, VM, real Incus or running exOS is involved. **Nothing sends a baseline yet, and what agents may do is unchanged.**

| Part | Source |
| --- | --- |
| Policy code of exOS | [`6cee675`](https://github.com/upmaru/exos/tree/6cee675d91adbf1120f44fd5c574fa36fde3e0e1) |
| Planner of the server | opsmaru_incus 0.2.13, from `mix.lock` at that time |
| Planner that states the disk | [`8fc7308`](https://github.com/upmaru/opsmaru-incus/tree/8fc73085a639232fe8de62988825392881712c7d) on `develop`, **not released** |

## Task 1.1

| Check | Coverage |
| --- | --- |
| [`baseline_test.exs`](../../../../server/test/macus/exos/baseline_test.exs) | The exact bytes for the default VM. Lists in twenty other orders and with a repeated name give the same bytes. Each other value gives another digest. No project, one ID for host and target, the limits of five VMs, and values that exOS would refuse. The owner grants that Macus writes find their approver, their reader and an agent's own project in it. |
| [`exos_baselines_test.exs`](../../../../server/test/macus/store/exos_baselines_test.exs), the document | No project, one and several from the store. The same bytes for records that were made in another order. A version of an image is listed from `current` until it is `dropped`, also after its name was removed. |
| The same file, the revision | A new store starts at the present time or later. The same content keeps revision, bytes and record as `sent`, `stored` and `active`. After a clock that went back, the next one is still higher. A higher revision that exOS reports gives a new one above it. So does a refusal. A report that is no revision changes nothing. |
| The same file, the records | Each step of design decision 9 for baseline, image and version, and each combination of state and event that is not one of them. `widen` works on an agreement in force. [`add-agent-repo-projects`](../../add-agent-repo-projects/evidence/task-1.1-project-records.md) uses it since, also for reads that exOS has not confirmed yet. The steps of `narrow` are in `agent_access_test.exs`, as before. The database refuses another value, a deletion, a changed event and a second record that counts. A store from before this keeps its agreements, which name no image. |
| [Policy check](../../../../Integration/scripts/check-exos-policy.exs) | exOS parses the baseline for no project, one, two and 64, with and without an image. It gets the same digest and the same canonical bytes. The owner grants of Macus fit into it. Ten baselines that are broken on purpose are `policy_malformed`. |

## Task 1.2, not complete

> Completed on 2027-01-02 with opsmaru_incus 0.2.15: [task 1.2](task-1.2-planned-creates.md). What follows is the state before that release.

**With opsmaru_incus 0.2.13, exOS would refuse every create of an agent.** This planner does not state the size of the disk. The baseline limits it, and exOS refuses a create that leaves a limited amount open. The [change that states it](https://github.com/upmaru/opsmaru-incus/pull/127) is merged there and not in a release. `providers/exos-incus` of exOS pins 0.2.13 too.

| Create | 0.2.13 refuses it for | The unreleased planner |
| --- | --- | --- |
| The profile of the appliance | the unknown disk | **Fits.** exOS asks for an approval and then allows it |
| A disk of 10 GiB in the request | the unknown disk | **Fits** |
| An empty profile | the unknown disk. **It cannot be told from the first row** | the unknown disk |
| A profile with `security.nesting` | the key, and the disk | the key |
| No limits | CPUs and memory, and the disk | CPUs and memory |
| 5 CPUs, or 4 GiB of memory | that amount, and the disk | that amount |
| A disk of 25 GiB in the profile, or in the request | the unknown disk. **The size is not seen** | the size of the disk |
| A virtual machine | the type, and the disk | the type, and the disk, whose second volume has no size |
| A host path | the path, and the disk | the path |
| Another network | the network, and the disk | the network |
| An alias that was moved to another image | the image, and the disk | the image |
| Another project | the project, and the disk | the project |

[`planned_creates_test.exs`](../../../../server/test/macus/exos/planned_creates_test.exs) checks the second column in the normal test run, with a copy of exOS's rules. The policy check compares both columns with exOS's own code. The unit test fails as soon as the installed planner states the disk, so the missing cases cannot be forgotten.

The profile is the one that design decision 2 describes. It was not read from an appliance.

## Repeat with local dependencies

From `server`, with trusted checkouts:

```sh
export MIX_ENV=test HEX_OFFLINE=1
mix test --warnings-as-errors test/macus/exos/baseline_test.exs \
  test/macus/exos/planned_creates_test.exs test/macus/store/exos_baselines_test.exs
mix run --no-start ../Integration/scripts/check-exos-policy.exs /path/to/exos
```

Each guard in the new code and in the migration was broken once, 49 changes in all, and a test failed each time.

## Still open

- **Task 1.2:** done here since. The provider of exOS needs opsmaru_incus 0.2.15 too.
- **Task 2.4:** a closed project leaves the document at once. Nothing may send that before exOS has confirmed owner grants without the project. [Task 2.3](task-2.3-baseline-send.md) holds it back until then. The approver entries of Macus, which stay today, are part of that task.
- **Tasks 2.4 and 3.1:** the owner grants still copy every image of the baseline into an agent's entry. They have to use the names in that agent's agreement. The column is there, and nothing fills it.
- **Task 3.2:** the numbers in the status. Task 2.3 reads the size of the VM.
- **Task 0.4:** the image with the renamed field.
