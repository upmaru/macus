# Tasks 2.1 and 2.4: instance reads and search through exOS

Recorded on 27 December 2026. **Nothing here ran against a real exOS.** Everything ran against fixtures and an isolated store: no VM and no installed Macus.

On the exOS route, `/mcp` forwards `search`, `incus_instance_list`, `incus_instance_get` and `incus_instance_state_get` to exOS. **No installed Macus takes this route.** Nothing in the server changes it from `direct`, and no release configures the exOS client.

The fixture `Macus.TestSupport.ExOSIntake` follows exOS's own documentation, code and tests at [upmaru/exos `0d6b479`](https://github.com/upmaru/exos/tree/0d6b4792c8cc80cc857555bb88f33c2ba36e9d6f). Its header lists the files. The tests are in `server/test/macus_web/mcp_exos_test.exs`. They call `/mcp` with real tokens, and TamaMCP checks every answer against the tool's output schema.

| Requirement | Test |
| --- | --- |
| Agents on an installed Macus keep today's path: the same tool definitions, Macus's own executors, and no request to a running exOS | `keeps every agent on today's path, with exOS running and configured` |
| A rollback returns to that path | `returns to today's path after a rollback` |
| The exOS route changes the description of `search`, which states exOS's limits, and one optional field of its answer, and no other part of the tools | `differ only in the search description and one optional field of its answer` |
| Host results first, exOS's contracts in its order, asked again each time, each source with the caller's limit | the first three tests of `search through exOS` |
| A search that exOS cannot take, and exOS away, slow or answering badly, still return host results and name exOS | `says when exOS cannot take the search, and still returns host results`, `returns host results and names exOS when it is away or answers badly`, `does not wait longer than a call for exOS` |
| The joined answer stays within 64 KiB and 1024 characters for a description, and exOS's results go before the host's | `keeps the limits of an answer when both sources are joined` |
| Each read is submitted once, with the scopes of the table, a new dispatch ID and exOS's contract version | `returns exOS's result for each of the three, submitted once` |
| Every other operation is not found and sends nothing, also for a token with changes allowed | `is not sent for any other operation, whatever the token may do` |
| Another `target_id` opens no stream | `is not sent for another target or with a key` |
| Denials and failures keep exOS's code and fields | `reports exOS's refusals and failures in exOS's words` |
| A lost answer is reported as such, with nothing changed and safe to call again. One submission. A new call is a new one | `whose answer is lost is reported as such and never sent again` |
| An execution that ends later is waited for within the call, and no result is claimed | `that ends later is waited for, and its lost data is not claimed`, `that has not ended with the call names its execution` |
| An execution that exOS accepted is named even if the call is ended while Macus is held up, and none is claimed that exOS has not accepted | `names its execution when the call is ended while Macus is held up`, `that exOS has not accepted when the call ends claims no execution` |
| Only the question about the status is repeated | `survives a failed question about its status, and stops at a refused one` |
| `exos_unavailable` without exOS, no other path to Incus, and host operations still run locally | `is exos_unavailable without exOS, and nothing goes around it` |
| Without a readable route nothing runs | `an unknown route runs nothing` |

Each important guard was broken once on purpose, and a test failed each time.

## Not covered

- **exOS does not dispatch the reads yet.** At exOS `2907257` its [Incus provider](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/docs/incus-provider.md) serves them. Core is still to accept their operation IDs at the intake and dispatch them ([task 2.15](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/openspec/changes/add-governed-incus-providers/tasks.md)).
- **`project_required`.** exOS has [specified it since](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/openspec/changes/add-governed-incus-providers/specs/governed-provider-execution/spec.md): HTTP 400 without an execution, with at most 32 names in `error.projects` and `error.more` when there are others. It is not built. The fixture here answers with a failed execution instead. Macus passes on every field of the error in both forms.
- **`read_own`.** Today exOS takes it from host configuration for each agent. Without it, exOS refuses every read. It has [specified](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/openspec/changes/add-governed-incus-providers/specs/governed-provider-execution/spec.md) that the signed `executions.read` is enough for governed executions, and has not built that yet.
- **Creates.** `execute` answers `not_found` for them, and `search` does not show them. They are to follow, and the route must not be switched before they do.
- **The exOS client's configuration.** Its key, gateway, host, target and domain have to come from the appliance seed (section 1 and the switch). Without them the exOS route answers `exos_unavailable`.
