# Task 1.3 — Make a project in Incus

The checks use isolated stores and a scripted Incus. What it does is from the source of Incus 7.0.1. No installation, VM, real Incus, running exOS or real agent is involved. **The task is still open, see below. Nothing calls the new module yet.**

| Part | Source |
| --- | --- |
| Rules of Incus | [7.0.1](https://github.com/lxc/incus/tree/v7.0.1) |
| Planner in the unit tests | opsmaru_incus 0.2.13, as in the lock file |
| Planner that states the disk, only in the opt-in policy check | opsmaru_incus [0.2.15](https://github.com/upmaru/opsmaru-incus/tree/v0.2.15) from source |
| Policy code of exOS, only in the opt-in policy check | [`6cee675`](https://github.com/upmaru/exos/tree/6cee675d91adbf1120f44fd5c574fa36fde3e0e1) |

All unit tests are in [`incus_project_test.exs`](../../../../server/test/macus/exos/incus_project_test.exs).

| Check | Coverage |
| --- | --- |
| The whole project | Mark, number, settings, profile, image and alias, compared as a whole. A second call writes nothing. |
| A stop | Before and after each of the 13 requests. The next call ends with the same project. Only a write that Incus never got is sent again. |
| A lost answer, and a refused request | At each of the 13 requests. A lost answer to a write counts by what Incus has. A refused write is not repeated in the same call. |
| The same name | Without the mark, also with the same settings, with another number, and one that comes in between. None is changed, and nothing in it is read. |
| Images | Only the version in use of each allowed image. One that Incus has nowhere ends the opening at that step, and a later call goes on. No request names an image server. |
| A project that is opened again | It keeps its content, a larger disk and its limits. A missing device is added. A changed setting, key, device or alias of the owner is named, and nothing is written. A change by somebody else at the same moment is not lost, and nothing is overwritten without an ETag. |
| A cancelled opening | At each of the 13 requests: no other write follows, and nothing is left afterwards. Taking it away was stopped before and after each of its 10 requests. |
| Something of the owner in it | An instance, a volume, an image, an alias or a changed setting: nothing is written. An instance that comes in between stays, and so does the project. |
| A project that the owner closed, or opens again meanwhile | It is not taken away. |
| The repository address | It is in no request, log, error or crash report. |
| A create in the project | The planner takes its profile and its image. The baseline refuses it only for `disk_bytes`, which 0.2.13 does not state. |

The code was changed in 54 places, one at a time, each guard among them, and a test failed each time. One guard had no test at first: a profile without an ETag. The new test also showed a wrong reason for an alias without an ETag, which is corrected.

**The size of the disk.** The opt-in [policy check](../../../../Integration/scripts/check-exos-policy.exs) ran with the two sources above, 10 tests. In it a create with the appliance's profile states a disk of 2 GiB, and exOS's own code finds that it fits. A unit test shows that a create in the project that Macus makes has the same effects as that one, apart from the name of the project. The two together are a strong sign, but not the check that the task asks for.

## Repeat with local dependencies

From `server`, with trusted checkouts of exOS and opsmaru-incus:

```sh
export MIX_ENV=test HEX_OFFLINE=1
mix test --warnings-as-errors test/macus/exos/incus_project_test.exs
mix run --no-start ../Integration/scripts/check-exos-policy.exs /path/to/exos /path/to/opsmaru-incus
```

## Still open

- **This task:** a release of opsmaru_incus that states the size of the disk, in the lock file. `refute PlannedCreates.states_disk?` then fails in the test of the made project, which has to show that the baseline allows all of a create.
- **A real Incus:** task 4.1. That includes the copy of an image without a server, which is known only from the source.
- **Task 1.5** calls the module, one opening at a time, and reads which names Incus has. `Macus.Store.AgentProjects.cancelled/0` names the openings to take back.
- **`deliver-exos-baseline` 3.1:** Incus has to have each allowed version in some project before the first agent project is opened.
