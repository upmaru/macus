# Tasks

Start after kritama/tama-dex `add-batch-execute` is released.

## 1. Server

- [ ] 1.1 Upgrade to `{:tama_dex, "~> 0.3.0"}`. Migrate the index, supervised children, MCP wrappers, behaviours, structs, tests and docs to `TamaDEX`. Verify single calls, cassette loading and the MCP 0/1/32/33-step boundaries.
- [ ] 1.2 Implement `execute_batch/2` in the ExOS executor after macus#86 stage 1. Verification: tests against an ExOS fixture that one request is sent and outcomes map, including `unknown`.
- [ ] 1.3 Cover the shared admission and response fixtures. Verify same-source aliases, mixed sources, host and provider mismatch, mount mapping, permission checks and no owner mutations. Verify signed bytes and stable IDs, refusal, full approval identity, pending lookup, changed content, confirmed stop, short and lost replies and zero replay.

## 2. Acceptance

- [ ] 2.1 On isolated appliance state, run a five-step build batch from an external agent. Verification: hardware acceptance record with one ExOS request and five journal step entries.
