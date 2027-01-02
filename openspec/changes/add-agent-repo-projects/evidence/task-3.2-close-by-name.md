# Task 3.2 — Projects that Macus made close only by name

The checks use isolated stores, the real control socket of the server with a scripted VM and exOS, and the real command line with a scripted server. No installation, VM, Incus, running exOS or real agent is involved.

**Neither command is in the help or in `docs/cli.md`.** They are published with the switch, as task 3.1 says. No installed Macus has a project that Macus made yet.

| Check | Coverage |
| --- | --- |
| [`control_test.exs`](../../../../server/test/macus/control_test.exs), both kinds open | On the direct route and on exOS, over the control socket itself: naming some and naming none closes only projects of the owner. A project that Macus opened between two calls stays too. The answer lists those that stay in `made_by_macus`, and the agent keeps its access. |
| The same part, the name of one that Macus made | Refused with 409, alone, beside open ones and beside a new one. Every record of projects, members and grants and the number of their events are as before. The same after that project is closed. |
| The same part, closing one | Exactly the one with the given number closes, of either kind, and no other. A wrong, missing or old revision, another number, a second call and a project that was closed and named again close nothing. |
| The same part, cancelling an opening | With each step that the store records (none, `made`, `covered`), on both routes: it is cancelled, and an old or a later revision changes nothing. The owner sees the agent that is to get it. A project that opens after the owner looked has the same revision. It is closed, and the answer does not say `cancelled`. |
| [`opening_test.exs`](../../../../server/test/macus/access/opening_test.exs) | The command after each of the first 14 steps of an opening: owner grants, baseline and list lose the project before Incus does, and nothing is left. The answer names the sides that Macus waits for. The command alone wakes the process that takes the project away, on both routes. What somebody put into the project stays. |
| [`closing_test.exs`](../../../../server/test/macus/access/closing_test.exs) | One of two projects closes for the VM and for exOS, and the other keeps both. Without exOS's answer it is not reported as closed, and another project that waits is not mentioned. |
| [`project_records_test.exs`](../../../../server/test/macus/store/project_records_test.exs) | The rule in the store, also while Macus is still making the project. |
| [`MCPClientTests.swift`](../../../../Tests/MacusTests/MCPClientTests.swift) | The output with both kinds, `--none`, `--json`, and the texts after closing on each route and before exOS or Incus has confirmed. A name without a project, a project that changed between the two requests, and an answer that is lost, cut off or unclear, after which nothing is sent again. The text for a cancelled opening on each route, also if the project was open when the command read it, and the other way round. Wrong arguments send nothing. |

Each guard in the new code was broken once, 41 changes in all, and a test failed each time.

## What `close` does not do

- **It does not wait until a cancelled project has left Incus.** That comes after the certificate, the owner grants and the baseline, and the text says that the project can still be there. `Macus.Access.Opening` does it, as [task 1.5](task-1.5-project-opening.md) shows.
- **No command lists the openings yet.** The owner has to know the name. That is part of task 3.1.
- **`--json`** is refused. Its form, with the number and the revision, is part of [`allow-app-agent-requests`](../../allow-app-agent-requests/tasks.md).
- Closing asks for no confirmation, as [decision 9](../../allow-app-agent-requests/design.md#9-the-owners-confirmation) there says.

## Repeat with local dependencies

From `server`:

```sh
export MIX_ENV=test HEX_OFFLINE=1
mix test --warnings-as-errors test/macus/control_test.exs test/macus/access/closing_test.exs test/macus/access/opening_test.exs test/macus/store/project_records_test.exs
```

From the repository:

```sh
swift test --disable-automatic-resolution -Xswiftc -warnings-as-errors --filter MCPClientTests
```
