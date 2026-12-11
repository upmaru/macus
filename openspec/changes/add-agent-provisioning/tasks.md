# Tasks

Start after macus#86 stage 1, upmaru/exos#13 and `add-model-providers`. Hardware acceptance uses isolated state directories.

## 1. Gateway

- [ ] 1.1 Merge ExOS `agents.*` into search and forward execute, with `provider_not_configured`. Verification: tests against an ExOS fixture.
- [ ] 1.2 Relay `agents.sign_in_required` and `agent_account_linked` on `/live`. Verification: protocol tests.
- [ ] 1.3 Add `macus agents revoke` and `macus agents slot create|delete`. Verification: CLI tests against an ExOS fixture, including a refused delete of a held slot.

## 2. App

- [ ] 2.1 Show the provisioning plan fields, sign-in requests with Open terminal, and slots on the Models page. Verification: app tests, and a check that no sign-in session content reaches logs, the access log or `/live`.
- [ ] 2.2 Show provisioned agents with lineage and spend on the Agents graph. Verification: app snapshot tests.

## 3. Acceptance

- [ ] 3.1 On isolated appliance state, have an external agent provision Codex on a ChatGPT subscription and pi on a relayed model, sign in slot 1 from Waiting for you, run a task in each, revoke Codex, provision a second Codex agent that starts signed in, then revoke both. Verification: hardware acceptance record.
