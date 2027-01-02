# Task 3.3 — What a project of the owner lacks

The checks use a scripted Incus, the real baseline of Macus and the real planner of opsmaru_incus 0.2.13, which is the one that exOS uses. No installation, VM, real Incus, running exOS or real agent is involved.

`macus mcp client projects` is not in the help yet. It is published with the switch.

## Design decision 2

All in [`profile_test.exs`](../../../../server/test/macus/incus/profile_test.exs), if nothing else is named.

| Case | Result |
| --- | --- |
| The profile of the appliance | Nothing to say. The same with limits for CPU and memory, with other device names and with a second managed disk. |
| The empty profile of a new project | Two problems and the two commands of the design. With only one missing, only that one. |
| A disk that is not the root, or the name `root` or `eth0` in use by something else | The disk or the network is missing. If its name is in use, the text says so and there is no command, because it would fail. |
| Another key in the profile | Named, also `limits.memory.enforce`. Its value is never shown. |
| Another type of device, a folder of the VM, another network | The device is named, and no value of it. |
| A restricted project has a value in `restricted.images.servers` | Named, whatever is on the list, and the text says that the setting has to be removed. An agent creates from an image in the project, and such a create names no server, so Incus refuses it. This was read in the source of Incus 7.0.1 (`AllowInstanceCreation` in `internal/server/project/permissions.go`) and not tried. Incus ignores the list in a project that is not restricted. |
| A project without its own profiles (`features.profiles=false`) | The problems without the commands, because these would change the project `default`. The scripted Incus does not share profiles. Only the decision of the check is tested. |
| Incus has no project of this name | Named. |
| A failed, damaged or late answer, a stopped runtime, an unsafe socket, a project that disappears between two requests | `unknown`, never "ready". The next project is still read. |
| The three limits | The check says nothing about amounts. See below. |

**The same as the baseline.** For each profile in the table, the test plans a create in this project and compares its effects with the grant for creates that Macus sends. The baseline refuses it for a setting, a device or a network exactly where the check names one.

**The commands.** The test reads the shown text as `incus profile device add` does, and runs it against the scripted Incus: in both orders, one at a time and twice. Afterwards the profile is the one of the appliance, the next check has nothing to say, and what was there before is unchanged. The `incus` program itself was not run.

**Who sees it.** [`control_test.exs`](../../../../server/test/macus/control_test.exs) has the answer on the private control socket: only for the projects that were named, and none for a refused command. [`MCPClientTests.swift`](../../../../Tests/MacusTests/MCPClientTests.swift) has the output and `--json`. No other code calls the check, so no route of the gateway and no operation for agents has it.

Each guard in the new code was broken once, 31 changes in all, and a test failed each time.

## To repeat with a release that states the disk

opsmaru_incus 0.2.13 does not state the size of a disk in a planned create, so exOS refuses each create for `disk_bytes`, also in a project that is ready. The tests say so with `refute PlannedCreates.states_disk?(effects)` and fail with a release that states it. Then:

- a create with the profile that the commands make has to fit the baseline completely;
- a profile without a size has to be refused as long as the agent names none, and to fit if it does. The check says nothing about this case. Decide then whether it should;
- `GetProject` and `GetProfile` have to give the check the same answers.

## Repeat with local dependencies

From `server`:

```sh
export MIX_ENV=test HEX_OFFLINE=1
mix test --warnings-as-errors test/macus/incus/profile_test.exs test/macus/control_test.exs
```

From the repository:

```sh
swift test --disable-automatic-resolution -Xswiftc -warnings-as-errors --filter MCPClientTests
```
