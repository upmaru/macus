# Task 3.4 — Status, doctor and the switch

The checks use fixtures: a scripted appliance, a scripted Incus, a scripted Incus access program and the report of exOS from its fixtures. No installation, VM, real Incus, running exOS or real agent is involved. The switch stays refused on every installed Macus, and nothing here is in the help or the docs before task 3.5.

## How it works

- `Macus.ExOS.Baseline.Status` makes the report. The private control socket has it at `GET /control/exos-baseline`.
- It asks the appliance at that moment whether exOS uses the last baseline, and only counts an answer if the host of the data disk was verified before and after it. It records and sends nothing.
- `Macus.ExOS.BaselineDelivery` keeps since when its checks have found the same. Every start needs a moment, so "not taken" and "not known" are problems only after a minute.
- The owner's entries beyond the baseline come from `Macus.Store.ExOSBaselines.outside/0` of [task 2.5](task-2.5-narrower-entries.md).
- `macus runtime status` prints the problems and `macus doctor` also the rest. With `--json`, both have the whole report in `exos_baseline`.

## Design decision 8

The texts are checked in [`status_test.exs`](../../../../server/test/macus/exos/baseline/status_test.exs), and the output of both commands, for people and as JSON, in [`ExosBaselineTests.swift`](../../../../Tests/MacusTests/ExosBaselineTests.swift).

| Case | `code` | Result |
| --- | --- | --- |
| In force | `active` | Doctor names the projects that the list and the certificate both have, and the images that are ready. Status has no line. |
| An entry of the owner names a closed project | `project_named` | Names the project and the entry. The same for an image version (`image_named`) and a limit (`limit_named`). |
| An entry goes beyond the baseline | `entry_beyond` | Names the entry, for a project, an image and a limit, until the owner has corrected it. This is the end of the verification of task 2.5. If exOS refused the last document for this and Macus cannot find the entry, the line says so. |
| Not in force for more than a minute | `waiting` | The line of the design. Before that, doctor has a note. A stopped runtime does not count. |
| Refused, and a higher revision did not help | `refused` | Has the reason if it is one that Macus knows, otherwise `unknown`. A refusal that a higher revision can help with is `waiting`. |
| The appliance takes no list | `unsupported` | The line of the design. |
| No image | `no_image` | The line of the design, with the command. |
| A profile without a disk or network | `project_not_ready` | What is missing, and a line for each command of [task 3.3](task-3.3-profile-check.md). |
| More in use than the VM has | `memory_full`, `disk_full` | See [task 3.2](task-3.2-limits.md). |

**Not known is said.** No answer, a broken one, a store or a process that is not there, and a host that is not verified each have a text that begins with or has "It is not known". The report then has no project, image or limit. In the commands the same is true for an error of the server and for an answer that they cannot read. A server without this route gives no line.

**On the direct path** exOS decides nothing for agents. There the last three rows are notes of doctor, and no problems. The rows about the list itself are the same on both paths.

**Names cannot control the terminal.** A name with control characters goes through the safe output that the commands already have.

## A project that Macus is still opening

In [`access_test.exs`](../../../../server/test/macus/incus/access_test.exs). `Macus.Incus.Access.show/1`, `coverage/1` and `limit/2` now look at it too.

| Case | The status | `project_access` of the agent |
| --- | --- | --- |
| Step `made`, and the VM left the project out as missing, not restricted, or for a reason that Macus does not know | A problem with the project, the reason and the command to cancel it | `refused` |
| Step `made`, and the list has not arrived | `project_opening` | `waiting` |
| Step `covered`, and the VM has started again without a list | `project_opening` | `waiting` |
| Step `covered`, and the VM leaves it out now, or names it as covered and left out | A problem with the reason | `refused` |
| No answer | `project_not_known` | `unknown` |
| The certificate covers it | No problem | `working` |

Before, each of these had no line, and a project without a known coverage could be `working`. This is the report about the certificate (`exos_incus_access`), and the report about the list does not repeat it.

## The switch

`exos_baseline` is the new condition. In [`mcp_exos_test.exs`](../../../../server/test/macus_web/mcp_exos_test.exs) everything else about Incus is there, and the switch is refused with this one alone added when exOS has not read the list, refuses it, or uses an earlier one without a project, when the appliance has no file or takes none, and when it does not answer. `status_test.exs` has the same for another host, for another file on the appliance, for a recorded refusal and for a project that Macus is still opening. No image is no reason to refuse.

## What others can see

For a token of an agent and one with every scope, on both paths, the test takes the whole answers of `/runtime/status`, `/runtime/health`, `/runtime/config`, the tool list, searches, and the operations for status and health on `/mcp`. Then the list stops being in force in four ways, an entry names a closed project, and the certificate no longer covers the other one. All answers stay the same byte for byte, and none has a name of a project or entry or a part of these lines. The gateway answers 404 at each path that could be this route.

## Guards

Each guard of both tasks was broken once, 46 changes in the server and 16 in the commands, and a test failed each time. Two in the server were not noticed at first, for a list that was refused before and for another file on the appliance. They have tests now. The test for the answers to tokens fails if the gateway adds one word of this report to its answers.

## Not done

- No real exOS, VM or Incus. That is task 4.1.
- Macus has no command that shows the log of exOS. The text for `refused` names the log, as in the design.
- An entry beyond the baseline in another field than projects, images and limits cannot be named, because Macus keeps only these of the owner's document.

## Repeat with local dependencies

From `server`:

```sh
export MIX_ENV=test HEX_OFFLINE=1
mix test --warnings-as-errors test/macus/exos/baseline test/macus/incus/access_test.exs test/macus_web/mcp_exos_test.exs test/macus_web/runtime_test.exs
```

From the repository:

```sh
swift test --disable-automatic-resolution -Xswiftc -warnings-as-errors --filter ExosBaselineTests
```
