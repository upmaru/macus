# Design

## Context

Macus serves MCP `search` and `execute` from tama-dex. tama-dex validates every step of a batch, then calls the executor's optional `execute_batch/2` once, or `execute/2` per step when the executor has none. ExOS accepts `steps` on `POST /executions`.

## Decisions

### 1. ExOS executor sends one request

The ExOS executor's `execute_batch/2` sends one `POST /executions` with `steps` and `on_error`, signed with one assertion whose request digest covers the body, and maps ExOS step outcomes to tama-dex's. `approval_required` returns the plan ID as for single calls.

### 2. Fallback before ExOS routing

Executors that run operations in Macus today have no `execute_batch/2`. tama-dex runs their steps in order, honouring `on_error`. This keeps the agent-facing contract the same before and after macus#86.

### 3. Never replay

A step whose outcome is lost is `unknown` and is never retried, by Macus or tama-dex.

## Risks

- **Mismatched limits.** Macus enforces the same 32-step limit as ExOS so a batch is never accepted by one and refused by the other.

## Open Questions

None.
