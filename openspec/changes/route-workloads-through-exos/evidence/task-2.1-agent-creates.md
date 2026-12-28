# Task 2.1: creates through exOS

Recorded on 28 December 2026. **Nothing here ran against a real exOS.** Everything ran against fixtures and an isolated store: no VM and no installed Macus.

On the exOS route, `/mcp` forwards `incus_instance_create` to exOS, with an idempotency key that Macus requires. **No installed Macus takes this route.** Nothing in the server changes it from `direct`, and no release configures the exOS client.

**No create can run yet.** exOS starts one only after the owner approved it, and Macus has no way to send that decision (task 2.11). The tests decide in the fixture instead.

The fixture `Macus.TestSupport.ExOSIntake` follows exOS's approval plan at [upmaru/exos `cbb10b8`](https://github.com/upmaru/exos/blob/cbb10b881e890306541b27796ce31bcc45aa7dfd/openspec/changes/add-governed-incus-providers/specs/governed-provider-execution/spec.md): the requirements "Governed writes at the intake", "Durable governed execution" and "Governed outcomes". **exOS has specified it and not built it.** Its code still answers `execution_forbidden` where the plan has `execution_not_readable`, also after a run, so the route must not be switched before exOS has built the plan. The tests are in `server/test/macus_web/mcp_exos_test.exs`, under "a create through exOS", unless another file is named.

| Requirement | Test |
| --- | --- |
| `search` shows the create with its key, only to an agent that may change | `is offered with the key that it needs, only to an agent that may change` |
| A create that waits claims no success and names its execution. The same call shows its state until it has ended. The bytes are the same each time, and the deadline is five minutes | `waits for the owner, and the same call shows its state until it ended` |
| After a lost answer and a restart of the store, the same call finds the execution, and one create runs | `is found again after its answer was lost and the server restarted` |
| The same call several times at once is one request | `is one request when the same call arrives several times at once`, and `of concurrent calls with one key, one binds it` in `server/test/macus/store/workload_dispatches_test.exs` |
| A changed call under a used key is refused and nothing is sent. A key is needed. Two agents can use the same key | `is refused when a key is used for a changed call, and needs a key` |
| The limit of a key is 256 bytes and not characters, and the field's description says so | `takes a key of up to 256 bytes, however few characters they are`, `is offered with the key that it needs, only to an agent that may change` |
| A repeated call still finds its execution after exOS withdrew the operation | `keeps its request when exOS changes or withdraws the contract` |
| The body has one form, also with many keys | `server/test/macus/exos/executions_test.exs` |
| Without a project the answer names those that exOS gives and asks for a new key, and one that exOS does not allow is refused | `names the projects when it has none, and is taken with a new key`, `that exOS does not allow created nothing, and its key stays bound` |
| `execution_forbidden` is final only when no other delivery can still be accepted, and stays open when the store cannot tell | `that exOS stops allowing is open until no earlier call can reach it`, `that exOS does not allow stays open without the table that could tell`, the same without the store, and `a delivery is settled once no other one of its dispatch can be accepted` in `server/test/macus/store/workload_dispatches_test.exs` |
| `execution_not_readable` claims neither an instance nor its absence | `that this caller may no longer read is not claimed either way` |
| Each of exOS's nine reasons for `not_submitted` has its own text and says that nothing was created. An unknown reason is not passed on | `that was not submitted says why, and that nothing was created` |
| Denied, failed and unknown each say what is known about the instance | `that the owner refuses, fails or loses says what is known` |
| At a stage that Macus does not know it claims neither an instance nor its absence | `claims neither an instance nor its absence at any other stage` |
| A call that ends early names the execution, or says that the outcome is not known | `that still waits when the call ends names its execution`, `that exOS has not accepted when the call ends is not claimed to be unsent` |
| A refused or lost repetition does not say that nothing was created | `that is refused on a repeated call may still exist`, `that Macus cannot look up is not claimed never to have been sent` |
| Look only, also after the owner took changes back, and tokens that are no agent client get `not_found`, and nothing is sent | `is not found for an agent that may not change, and nothing is sent` |
| Another `target_id` opens no stream | `is not sent for another target` |
| Nothing is sent when the dispatch or the delivery cannot be stored, and another call with the key is not ruled out. The same holds for a first call that exOS refuses | `is not sent when Macus cannot remember it`, `that exOS refuses at first does not deny another call with its key` |
| With the digest's secret deleted or replaced, a repeated call sends nothing and its outcome is not known, also with another input. New keys work | `is not known when the secret of its digest is gone or another one` |
| A secret that others can reach or that is damaged is left alone, and no create is sent | `is not sent while others can reach the secret, or it is damaged`, and `server/test/macus/store/dispatch_secret_test.exs` |
| Neither the input nor the key is in the store, and the digest of the body does not fit without the secret | `leaves neither its input nor its key in the store` |
| The database refuses to change or delete a stored dispatch or delivery | `the database refuses to change or delete a binding or a delivery` in `server/test/macus/store/workload_dispatches_test.exs` |

Each important guard was broken once on purpose, and a test failed each time. The check of `target_id` is made twice, before the dispatch is stored and before the request is signed. With one of the two removed, the other still refuses the call.

## Not covered

- **The owner's approval.** exOS has specified `POST /executions/{id}/approvals` and not built it. Macus does not send a decision yet (task 2.11).
- **Stages that Macus does not know.** For every stage that is not in exOS's list, and for a create that is `denied`, which exOS rules out, Macus says that the instance may have been created. It claims neither success nor failure.
- **An instance left over by a failed create.** exOS's `failed` does not say whether something was left, so Macus tells the agent to look.
- **A plan outside the policy, and a host entry withdrawn while waiting.** Macus sees both as `not_submitted`, which is covered. The checks are exOS's own.
- **A larger difference between the clocks.** Macus allows for a minute. exOS accepts 30 seconds by default, and a host could configure it otherwise.
- **How long exOS keeps an execution.** If exOS lost its journal, a repeated call would be a new request to it, which would need a new approval.
- **`execution_status`.** exOS does not offer it yet, so an agent sees the state of a create by repeating the call.
