# Task 2.20 — Owner policy and signed scopes

The checks use isolated Macus stores, private socket fixtures and the policy modules from [exOS bd8b784](https://github.com/upmaru/exos/tree/bd8b784/lib/exos). No installation, VM or running exOS is involved.

| Check | Coverage |
| --- | --- |
| `agent_access_test.exs` | Macus adds only missing owner roles that fit the baseline. It keeps the target reader after the last agent leaves, restores a missing role on verification, and avoids a repeated write. Listing never repairs policy. A create needs an approver for the same target, operation and project in both documents. Reads are independent. An extra selector beyond 256 fails before sending. An unrelated refused read does not prevent repair of an existing owner document. |
| `agent_access_test.exs` at the document limits | A full 256-entry reader list still allows revocation, even with a new agreement and a lost PUT reply. A 262,144-byte document still allows closure of one project. Only the reduced document can be confirmed. A refused reduction leaves closure outstanding. With both roles in place, an additional read that exceeds 256 grants or the byte limit also waits behind the withdrawal. Local rejections record no extra sends. Role repair and the requested read resume once there is room. |
| `agent_access_test.exs`, lost replies at the limits | Macus records what a fresh policy shows before it sends anything new. A closed project whose confirmation was lost is confirmed. An agent whose read never fitted can be removed. A read that exOS took without a reply stays, also while a later document is unanswered, and then loses only a closed project. While an earlier document can still arrive, nothing is recorded. An entry from an earlier store counts only if it has all three reads in each of its projects and the baseline still gives Macus each of them. Any other entry is written again, or goes when the baseline allows no more. A reduced document leaves it out too, and the read waits for room. A new agreement to changes is always written again. The fixture refuses approvers and readers beyond the baseline, as exOS does. |
| `agent_access_test.exs`, `channels_test.exs` | The private fixture verifies signed assertions for the list, activity, journal, waiting preview, decision path, join, policy read and policy replacement. The upgrade has no scopes. A different socket fails even for the same UID. No decision is delivered to an execution. |
| `agent_test.exs`, `preview_test.exs` | Bearers do not receive the owner scopes. A bearer named `owner` is a different principal. Only a waiting create supplies a preview sequence or decision ID. |
| [Policy check](../../../../Integration/scripts/check-exos-policy.exs) | exOS parses the recovery and generated documents, checks containment and computes both roles independently. Removing the target reader leaves approver coverage but removes operator access. With no open projects Macus adds no empty approver selector. Narrowing the baseline first makes a retained approver or reader an excess entry in exOS. |

Run the policy check from `server` with a trusted local exOS source tree.

```sh
MIX_ENV=test mix run --no-start ../Integration/scripts/check-exos-policy.exs /path/to/exos
```

## Still open

- The role checks establish the policy inputs to visibility. A fixture still needs to follow the same execution through its waiting preview and end, then hide the end without the operator role.
- No CLI or live topic calls the request builders. The relay must check the owner's decision, the exact pending plan and any outstanding withdrawal. Host journal access belongs to 2.22.
- The baseline here is a fixture. Provisioning the baseline and assigning projects to individual agents remain separate work. Existing selectors have no identifiers and can have another author. Macus retains them when closing a project. Since task 2.4 of [`deliver-exos-baseline`](../../deliver-exos-baseline/evidence/task-2.4-order.md) that no longer includes the approver entries that Macus itself wrote: it writes one for each project and takes it out when the project closes. The [baseline must keep a project](../../deliver-exos-baseline/design.md#why-the-baseline-gets-shorter-last) while any such selector still names it. A reduction cannot override an incompatible baseline.
