# Tasks

Start after macus#86 stage 1, upmaru/exos#13 and `add-model-providers`. Hardware acceptance uses isolated state directories.

## 1. Gateway

- [ ] 1.1 Merge ExOS `agents.*` into search and forward execute, with `provider_not_configured`. Verification: tests against an ExOS fixture.
- [ ] 1.2 Relay `agents.sign_in_required` and `agent_account_linked` on `/live`. Verification: protocol tests.
- [ ] 1.3 Add `macus agents revoke`. Verification: CLI test against an ExOS fixture.

## 2. App

- [ ] 2.1 Show the provisioning plan fields, sign-in requests with the allowlist check, and Open terminal. Verification: app tests, including a refused non-allowlisted URL.
- [ ] 2.2 Show provisioned agents with lineage and spend on the Agents graph. Verification: app snapshot tests.

## 3. Acceptance

- [ ] 3.1 On isolated appliance state, have an external agent provision Codex on a ChatGPT subscription and pi on a relayed model, sign in from Waiting for you, run a task in each, then revoke both. Verification: hardware acceptance record.
