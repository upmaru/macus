# Tasks

Start after macus#86 stage 1, upmaru/exos#13 and `add-model-providers`. Hardware acceptance uses isolated state directories. The first release is design decision 9: 1.1 for pi, 1.4, 1.5, the plan sheet in 2.1, 2.2 and 3.2.

## 1. Gateway

- [ ] 1.1 Merge ExOS `agents.*` into search and forward execute, with `provider_not_configured`. Verification: tests against an ExOS fixture.
- [ ] 1.2 Relay `agents.sign_in_required` and `agent_account_linked` on `/live`. Verification: protocol tests.
- [ ] 1.3 Add `macus agents revoke` and `macus agents slot create|delete`. Verification: CLI tests against an ExOS fixture, including a refused delete of a held slot.
- [ ] 1.4 Forward `instance.mounts.*` with Mac path mapping, and `agents.tasks.*` with long-poll. Verification: tests for mapped paths, refused paths and a 30-second wait.
- [ ] 1.5 Add the `macus-delegate` skill and `macus skill install|show`, confirming Claude Code's and Codex's skill folders and format against pinned versions. Verification: tests installing into a temporary home, replacing an unmodified copy, keeping a modified one, and a check that every operation, argument and error the skill names is in Macus `search`.

## 2. App

- [ ] 2.1 Show the provisioning plan fields, sign-in requests with Open terminal, and slots on the Models page. Verification: app tests, and a check that no sign-in session content reaches logs, the access log or `/live`.
- [ ] 2.2 Show provisioned agents with lineage, spend and running delegated tasks on the Agents graph. Verification: app snapshot tests.

## 3. Acceptance

- [ ] 3.1 On isolated appliance state, have an external agent provision Codex on a ChatGPT subscription and pi on a relayed model, sign in slot 1 from Waiting for you, run a task in each, revoke Codex, provision a second Codex agent that starts signed in, then revoke both. Verification: hardware acceptance record.
- [ ] 3.2 First acceptance: with a model server on the local network registered as `local-<id>` and the skill installed, Claude on the Mac lists providers, creates a git worktree, then in one batch mounts it, provisions pi on that server and starts a task; it steers once, reads the result and commits after review. Verification: hardware acceptance record.
