# Task 3.2 — The limits of the VM

The checks use fixtures: a scripted appliance, a scripted Incus and the report of exOS from its fixtures. No installation, VM, real Incus or running exOS is involved.

The baseline has the size of the VM since [task 2.3](task-2.3-baseline-send.md). Now `macus doctor` shows it, with how much the containers of agents have of it. `macus runtime status` has a line only if they have more. [Task 3.4](task-3.4-status.md) describes both commands.

All cases are in [`status_test.exs`](../../../../server/test/macus/exos/baseline/status_test.exs).

| The VM | Memory together | Disk together | One container |
| --- | --- | --- | --- |
| Default: 4 CPUs, 4 GiB, 32 GiB | 3 GiB | 24 GiB | Up to 4 CPUs |
| 1 CPU, 1 GiB, 32 GiB | 512 MiB | 24 GiB | Up to 1 CPU |
| Larger: 8 CPUs, 8 GiB, 64 GiB | 7 GiB | 48 GiB | Up to 8 CPUs |
| 2 CPUs, 3.5 GiB, 10 GiB | 2.5 GiB | 7.5 GiB | Up to 2 CPUs |

For each one the test compares the shown numbers with the document that Macus put on the appliance.

**A VM that became smaller than what its containers have.** Containers with 3 GiB of memory and 24 GiB of disk fit at first. Then the VM has room for 2 GiB and 12 GiB. The new baseline comes into force, and status has one line for the memory and one for the disk, with both numbers. Macus sends Incus no change. Exactly as much as there is room for is no problem, and one byte more is one.

## How the use is counted

`Macus.Incus.Usage` asks the owner's Incus once and counts as the code of exOS does (`lib/exos/providers/usage.ex` there, read and not run):

- The limits of each instance with its profiles, and not what it uses at the moment.
- No memory for a stopped instance, but its disk.
- Only the projects in the last baseline.
- An instance without all three limits is in no amount. The line says how many there are.

An answer that is late, not whole or not there gives "not known", and never zero. Amounts are rounded so that a limit is never shown too high and a use never too low.

## Not done

- No real exOS has refused a create for these numbers. That is task 4.1.
- Design decision 7 says that `macus mcp project list` shows these numbers. There is no such command. They are in `macus doctor`.

## Repeat with local dependencies

From `server`:

```sh
export MIX_ENV=test HEX_OFFLINE=1
mix test --warnings-as-errors test/macus/exos/baseline/status_test.exs
```
