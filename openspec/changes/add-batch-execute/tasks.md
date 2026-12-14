# Tasks

TamaDEX 0.3.0 is in use. Keep the #94 refusal behavior until the ExOS route supports the signed batch contract.

## 1. Server

- [x] 1.1 Adopt `{:tama_dex, "~> 0.3.0"}` and migrate the index, adapters, wrappers, tests and docs. [Macus #94](https://github.com/upmaru/macus/pull/94) verified cassette loading, single calls and refusal of two valid Incus steps with zero fixture requests.
- [ ] 1.2 Implement `execute_batch/2` in the ExOS executor after macus#86 stage 1. Verification: tests against an ExOS fixture that one request is sent and outcomes map, including `unknown`.
- [ ] 1.3 Test the MCP boundaries with an empty list (`invalid_arguments`), 1 and 32 valid steps, and 33 (`batch_too_large`). Cover the shared admission and response fixtures. Verify same-source aliases, mixed sources, host and provider mismatch, mount mapping, permission checks and no owner mutations. Verify signed bytes and stable IDs, refusal, full approval identity, pending lookup, changed content, confirmed stop, short and lost replies and zero replay.
- [ ] 1.4 Verify zero dispatch for current registrations and unsupported remote targets. With test-only local adapters cover missing opt-in, missing or faulty validator, refusal at step 3 under both modes, and successful validation before ordered calls. Check callback precedence and no fallback after remote submission.

## 2. Acceptance

- [ ] 2.1 On isolated appliance state, run a five-step build batch from an external agent. Verification: hardware acceptance record with one ExOS request and five journal step entries.
