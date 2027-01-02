# Task 1.2 — What a planned create needs

The checks use the planner of opsmaru_incus against a scripted Incus, the baseline that Macus writes, and the policy code of exOS from source. No installation, VM, real Incus, running exOS or real agent is involved.

| Part | Source |
| --- | --- |
| Planner | opsmaru_incus 0.2.15, from `mix.lock` |
| Policy code of exOS, only in the opt-in policy check | [`586100d`](https://github.com/upmaru/exos/tree/586100dc919c1d1cfad1faee212d5cdcdb571a4a) |

The baseline is for a VM in its default setting. One container may have 4 CPUs, 3 GiB of memory and a disk of 24 GiB.

| Create | Size of the disk in the plan | The baseline |
| --- | --- | --- |
| The profile of the appliance | 2 GiB, from the profile | **Fits** |
| A disk of 10 GiB in the request | 10 GiB, from the request | **Fits** |
| A profile without a size, and 2 GiB in the request | 2 GiB, from the request | **Fits** |
| A profile without a size, and none in the request | Not known | Refused for the disk |
| An empty profile | Not known | Refused for the disk |
| A profile with `security.nesting` | 2 GiB | Refused for the key |
| No limits | 2 GiB | Refused for CPUs and memory |
| 5 CPUs, or 4 GiB of memory | 2 GiB | Refused for that amount |
| A disk of 25 GiB in the profile, or in the request | 25 GiB | Refused for the disk |
| A virtual machine | Not known, because its second volume has no size | Refused for the type and the disk |
| A host path | 2 GiB | Refused for the path |
| Another network | 2 GiB | Refused for the network |
| An alias that was moved to another image | 2 GiB | Refused for the image |
| Another project | 2 GiB | Refused for the project |

[`planned_creates_test.exs`](../../../../server/test/macus/exos/planned_creates_test.exs) checks the size and the whole answer of each row in the normal test run, with a copy of exOS's rules. The [policy check](../../../../Integration/scripts/check-exos-policy.exs) compares each row with exOS's own code. There, a create that fits still asks for an approval and is allowed after it. Each other one is denied by the baseline.

The sizes in the baseline and in the planner were broken in five ways, one at a time: no limit for the disk, a limit as large as the data disk, a planner that does not know the size, one that leaves it out, and one that makes one up. The unit tests and the policy check failed each time.

The profile is the one that design decision 2 describes. It was not read from an appliance.

## Repeat with local dependencies

From `server`, with a trusted checkout of exOS:

```sh
export MIX_ENV=test HEX_OFFLINE=1
mix test --warnings-as-errors test/macus/exos/planned_creates_test.exs
mix run --no-start ../Integration/scripts/check-exos-policy.exs /path/to/exos
```

## Still open

- **exOS:** its provider makes the plan that counts, and at the commit above it locks opsmaru_incus 0.2.13. Until the appliance has an exOS with 0.2.15 or later, exOS refuses every create of an agent.
- **Task 4.1:** a real Incus and exOS.
