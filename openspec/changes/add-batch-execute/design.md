# Design

## Context

[Macus #94](https://github.com/upmaru/macus/pull/94) adopted [TamaDEX 0.3.0](https://github.com/kritama/tama-dex/releases/tag/v0.3.0) and recompiled the MCP wrappers. The published schema recognizes both forms of `execute`. The current Incus, native Incus and Macus runtime executors handle single calls only. A valid batch that passes preflight reaches no `execute/2` call and returns `not_batchable` with `dispatched: false`.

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

For ExOS routes, require a batch-capable gateway adapter and a target that supports the signed batch contract. If either is missing, refuse an otherwise valid batch with `not_batchable` and `dispatched: false` before submission. Never split it into single requests or switch to a local executor. A lost reply after submission is an uncertain outcome.

After #86 stage 1, the ExOS adapter implements `TamaDEX.Executor.execute_batch/2`. It checks the target before sending the signed request. The callback takes precedence over local fallback. An unsupported target yields a pre-dispatch refusal. Approval, pending work and partial or lost replies never trigger another execution path.

### 2a. Local eligibility

Keep the three existing registrations single-call only. Under [TamaDEX's dispatch rules](https://github.com/kritama/tama-dex/blob/v0.3.0/lib/tama_dex/batch.ex), a future local executor without `execute_batch/2` needs both host-supplied `batch_fallback: :local` and a side-effect-free `validate_batch/2`. No request or cassette may opt in. After ordinary checks, the validator receives all ordered call/input pairs and the error mode once. Only `:ok` permits sequential execution of those pairs.

An ineligible step returns `{:error, step, :not_batchable}` with a one-based index. Incompatible target or provider reasons map to `batch_refused`. Missing opt-in, missing validator, invalid replies and validator exceptions refuse without dispatch. Neither error mode bypasses validation. After admission, stop on a validated operation failure under `stop` and proceed under `continue`. An unknown outcome halts local dispatch in both modes.

### 3. Responses

Use the four mutually exclusive MCP responses defined by [TamaDEX 0.3.0](https://github.com/kritama/tama-dex/blob/v0.3.0/lib/tama_dex/mcp.ex). The examples use one-based indices.

- `{"approval_required":{"execution_id":"ex_42","plan_id":"plan_42","plan_digest":"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","step_id":"s1"},"dispatched":false}` pauses the entire batch. No step ran. Review the complete bound preview before deciding.
- `{"error":{"kind":"batch_refused","details":{"step":2,"kind":"not_permitted"},"message":"Step refused","dispatched":false}}` is a definitive admission refusal. Preserve `batch_too_large`, `mixed_sources` and `not_batchable` as distinct kinds. Never turn a transport failure into a refusal.
- `{"pending":{"execution_id":"ex_42"},"dispatched":true}` identifies accepted work whose effects cannot yet be excluded. Recover by status, never by starting another batch.
- `steps` and `dispatched` carry the ordered outcomes. Preserve `execution_id` when known. Each step carries its one-based `index`, `cassette`, `operation_id`, `source` and `status`. Use `ok` with `result`, `failed` with a validated `operation_error`, `unknown` with a bounded `error`, or `not_run` without a payload. Batch `dispatched` means at least one operation ran or may have run. Single-call error semantics stay unchanged.

Map a verified pause to `{:approval_required, approval}`, an explicit pre-dispatch refusal to `{:refused, reason}`, an accepted execution still running to `{:pending, execution_id}` and terminal receipts to `{:outcomes, execution_id, entries}` using the released [TamaDEX executor contract](https://github.com/kritama/tama-dex/blob/v0.3.0/lib/tama_dex/executor.ex). Here `entries` pairs each one-based request index with its outcome. Check identity and uniqueness before exposing a result. Preserve successful receipts even when others are missing. Never label a missing result as a confirmed failure. Resolve remote receipts by stable step ID, then return indexed entries to Dex. Preserve the execution ID across bounded waits. Keep the approval preview in ExOS, fetch it over the authenticated path and disable approval for missing details. The MCP wrapper must surface top-level errors and partial failures with their structured outcomes intact.

On `approval_required`, use the existing execution and the designated pending step as the approval anchor. The plan digest covers the entire ordered batch, resolved inputs, versions, identities and error mode. Present all steps including any toolchain and skill pins. Relay the authenticated owner’s signed decision through `POST /executions/{id}/approvals`. ExOS rechecks grants, deadline and resolution before dispatching the approved plan once. Rejection, expiry or drift leaves all steps unstarted. Recover with a fresh signed `GET /executions/{id}`. A receipt lookup cannot recreate lost output or authorize replay.

### 4. Interrupted execution

Only the component controlling dispatch can stop the sequence. If a host explicitly enables validated local fallback, a lost or invalid outcome stops further calls even under `continue`. ExOS also stops at an uncertain provider step and records the untouched suffix. A remote observer preserves independently validated receipts and marks every missing, invalid or ambiguous entry `unknown`. Only explicit proof of non-dispatch permits `not_run`. A short five-step reply containing receipts 1–3 leaves **both** 4 and 5 unknown. A lost whole reply leaves every step unknown. Never replay or fall back after remote submission.

## Verification

Exercise the released TamaDEX 0.3.0 contract with the shared ExOS #13 fixtures. A remote rejection, pause or partial response must never trigger the local executor.
