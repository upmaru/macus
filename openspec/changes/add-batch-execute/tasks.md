# Tasks

Start after kritama/tama-dex `add-batch-execute` is released.

## 1. Server

- [ ] 1.1 Update tama_dex and accept the batch form on `/mcp`. Verification: MCP protocol tests for a batch, a refused step and the 32-step limit.
- [ ] 1.2 Implement `execute_batch/2` in the ExOS executor after macus#86 stage 1. Verification: tests against an ExOS fixture that one request is sent and outcomes map, including `unknown`.

## 2. Acceptance

- [ ] 2.1 On isolated appliance state, run a five-step build batch from an external agent. Verification: hardware acceptance record with one ExOS request and five journal step entries.
