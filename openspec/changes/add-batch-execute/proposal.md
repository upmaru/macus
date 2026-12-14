# Proposal

## Why

Agents often need several operations in a row, such as a handful of `incus_instance_exec` calls. Each `execute` costs a model turn and a Macus-to-appliance round trip. [Macus #94](https://github.com/upmaru/macus/pull/94) already exposes the TamaDEX 0.3.0 batch schema. Its current executors refuse batches before dispatch. This proposal adds one-request execution through [ExOS #13](https://github.com/upmaru/exos/pull/13).

## What Changes

- Preserve single calls and validate 1–32 ordered steps with optional `on_error` through TamaDEX.
- Macus's ExOS executor implements `TamaDEX.Executor.execute_batch/2` for eligible batches. Preserve one signed request, one approval, execution identity and per-step receipts. Reject mixed routing sources before dispatch.
- Keep local fallback disabled for the current executors. A future local opt-in requires a trusted registration and whole-batch validation before the first call.

## Capabilities

### New Capabilities

- `batch-execute`: the batch form of Macus `execute` and how each executor runs it.

### Modified Capabilities

None.

## Impact

- **Prerequisites:** Macus #86 stage 1 and ExOS #13 `add-batch-execution` for the remote path.
- **Server:** Build on the `~> 0.3.0` dependency, migrated adapters and compiled MCP wrappers in #94. Preserve the package, profiles, cassette format, Mix command and telemetry names.
