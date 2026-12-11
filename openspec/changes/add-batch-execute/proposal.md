# Proposal

## Why

Agents often need several operations in a row, such as a handful of `instance.exec` calls. Each `execute` costs a model turn and a Macus-to-appliance round trip. kritama/tama-dex `add-batch-execute` adds a batch form to `execute`, and upmaru/exos#13 (`add-batch-execution`) lets ExOS run a batch as one request.

## What Changes

- Macus's `execute` accepts the batch form through tama-dex: up to 32 steps and `on_error`.
- Macus's ExOS executor implements `execute_batch`, sending one `POST /executions` with one signed assertion covering the whole batch.
- Until macus#86 stage 1 routes operations to ExOS, the current executors use tama-dex's sequential fallback, so batches already save model turns.

## Capabilities

### New Capabilities

- `batch-execute`: the batch form of Macus `execute` and how each executor runs it.

### Modified Capabilities

None.

## Impact

- **Prerequisites:** kritama/tama-dex `add-batch-execute`; upmaru/exos#13 `add-batch-execution` and macus#86 for the single-request path.
- **Server:** a tama_dex update and the ExOS executor callback.
