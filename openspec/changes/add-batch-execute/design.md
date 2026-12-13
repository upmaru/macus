# Design

## Context

Macus consumes the tools and handlers from [TamaDEX 0.3.0](https://github.com/kritama/tama-dex/pull/7). Recompile the wrapper modules with the new schemas. Migrate `@behaviour`, `@impl`, aliases and struct matches together. Preserve the single-call form and use the optional `TamaDEX.Executor.execute_batch/2` for remote execution.

## Decisions

### 1. Admission

Resolve each cassette and operation from the authorized catalogue. Compare the verified Dex routing source, independently of the host, cassette name and skill metadata. Mixing `exos` and `exos_skills` returns `mixed_sources` before forwarding, even on one host. Different `skills_<source>` cassettes can share `exos_skills`. Preserve aliases and require one target and one compatible provider binding. Never split a batch to bypass admission. A single `agents.provision` with tools and skills remains one governed operation.

Validate scopes, confirmation and schemas up front. Apply the single-call checks to every step, including provider registration, share mapping, exact skill keys and digest pins. Reject owner-only source mutations and interactive calls. Reject incompatible targets or providers with `batch_refused` and a one-based step index. Return `batch_too_large` for 33 otherwise valid steps before a generic schema error can mask it.

### 2. One signed request

Extend [execution intake](https://github.com/upmaru/exos/blob/4c057e4d837913817f487e4817f5a8ae43802391/docs/execution-intake.md) with explicit `on_error` for batch requests (default `stop` at MCP). A one-step call without this field retains the existing single-call contract. One `POST /executions` carries the ordered steps. For example, after the gateway resolves a registered read:

```json
{
  "dispatch_id": "dispatch_read_42",
  "steps": [
    {"step_id": "s1", "operation_id": "fixture.read", "contract_version": "1", "input": {"profile": "alpha"}},
    {"step_id": "s2", "operation_id": "fixture.read", "contract_version": "1", "input": {"profile": "beta"}}
  ],
  "on_error": "stop"
}
```

The gateway assigns unique stable step IDs and selects exact contract versions. Bind the full ordered request including `on_error`, caller, target, generation and original deadline to a stable dispatch ID before sending. Reserve all required per-step idempotency keys atomically under the governed operation rules. Reject duplicate keys and conflicting reuse. Consume routing selectors and keys at the gateway. Sign the exact final inline bytes with one fresh assertion. A matching redelivery recovers the existing execution only. Changed bytes under the same dispatch ID conflict. A changed plan requires fresh approval. Never resume by resubmitting the batch.

Check support for [ExOS #13](https://github.com/upmaru/exos/pull/13) before routing a batch. Refuse unsupported remote batches without decomposing them. Before ExOS routing, local executors without the callback may use sequential fallback.

### 3. Responses

Use one-based indices and four mutually exclusive batch responses. On the MCP boundary:

- `{"approval_required":{"execution_id":"ex_42","plan_id":"plan_42","plan_digest":"sha256:…","step_id":"s1"},"dispatched":false}` pauses the entire batch. No step ran. Review the complete bound preview before deciding.
- `{"error":{"kind":"batch_refused","details":{"step":2,"kind":"not_permitted"},"message":"Step refused","dispatched":false}}` is a definitive admission refusal. Preserve `batch_too_large`, `mixed_sources` and `not_batchable` as distinct kinds. Never turn a transport failure into a refusal.
- `{"pending":{"execution_id":"ex_42"},"dispatched":true}` identifies accepted work whose effects cannot yet be excluded. Recover by status, never by starting another batch.
- `steps` and `dispatched` carry the ordered outcomes. Preserve `execution_id` when known. Each step identifies its cassette, operation ID and routing source. Use `ok` with a result, `failed` with a validated operation error, `unknown` with a bounded error, or `not_run` without a payload. Batch `dispatched` means at least one operation ran or may have run. Single-call error semantics stay unchanged.

Map a verified pause to `{:approval_required, approval}`, an explicit pre-dispatch refusal to `{:refused, reason}`, an accepted execution still running to `{:pending, execution_id}` and terminal receipts to `{:outcomes, execution_id, entries}` per TamaDEX #7. Here `entries` pairs each one-based request index with its outcome. Check identity and uniqueness before exposing a result. Preserve successful receipts even when others are missing. Never label a missing result as a confirmed failure. Resolve remote receipts by stable step ID, then return indexed entries to Dex. Preserve the execution ID across bounded waits. Keep the approval preview in ExOS, fetch it over the authenticated path and disable approval for missing details. The MCP wrapper must surface top-level errors and partial failures with their structured outcomes intact.

On `approval_required`, use the existing execution and the designated pending step as the approval anchor. The plan digest covers the entire ordered batch, resolved inputs, versions, identities and error mode. Present all steps including any toolchain and skill pins. Relay the authenticated owner’s signed decision through `POST /executions/{id}/approvals`. ExOS rechecks grants, deadline and resolution before dispatching the approved plan once. Rejection, expiry or drift leaves all steps unstarted. Recover with a fresh signed `GET /executions/{id}`. A receipt lookup cannot recreate lost output or authorize replay.

### 4. Interrupted execution

Only the component controlling dispatch can stop the sequence. In local fallback a lost or invalid outcome stops further calls even under `continue`. ExOS also stops at an uncertain provider step and records the untouched suffix. A remote observer preserves independently validated receipts and marks every missing, invalid or ambiguous entry `unknown`. Only explicit proof of non-dispatch permits `not_run`. A short five-step reply containing receipts 1–3 leaves **both** 4 and 5 unknown. A lost whole reply leaves every step unknown. Never replay or fall back after remote submission.

## Verification

Exercise the same fixtures as TamaDEX #7 and ExOS #13. A remote rejection, pause or partial response must never trigger the local executor.
