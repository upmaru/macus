# Tasks

Direct orchestration requires macus#86 stage 1, governed Incus create and access in ExOS, and share mounts. Pi delegation additionally requires upmaru/exos#13, #24 and `add-model-providers`. Hardware acceptance is opt-in and uses isolated state directories. The first release covers 1.1 for pi, 1.4, 1.5, the plan sheet in 2.1, 2.2, 3.2 and 3.3.

## 1. Gateway

- [ ] 1.1 Merge ExOS `agents.*` into search and forward execute, with `provider_not_configured`. Test implicit pi, explicit profiles and tools, unsupported inputs, missing attach/build authority and unchanged delegation scopes against an ExOS fixture.
- [ ] 1.2 Relay `agents.sign_in_required` and `agent_account_linked` on `/live`. Verification: protocol tests.
- [ ] 1.3 Add `macus agents revoke`, `macus agents slot create|delete`, and headless `macus agents sign-in <instance|slot>` attaching to ExOS's sensitive PTY WebSocket (with raw TTY + resize forwarding and zero logged/buffered PTY bytes). Verification: CLI tests against an ExOS fixture, including a refused delete of a held slot, single-use PTY attach, resize, exit-triggered status completion, and zero PTY output in logs or access log.
- [ ] 1.4 Forward `instance.mounts.*` with Mac path mapping, and `agents.tasks.*` with long-poll. Verification: tests for mapped and refused paths on both standalone and provisioning requests, direct exec refused without its grant, and a 30-second task wait.
- [ ] 1.5 Add the `macus-delegate` skill and `macus skill install|show`, confirming Claude Code's and Codex's skill folders and format against pinned versions. Verification: offline tests distinguishing the local helper from `macus skills`, installing into a temporary home, replacing an unmodified copy, keeping a modified one, and a check that every operation, argument and error the skill names is in Macus `search`.

## 2. App

- [ ] 2.1 Show the provisioning plan fields (including subscription egress hosts, `not enforced (subscription)` budget and `waiting_for_sign_in` status), sign-in requests with Open terminal attaching to ExOS's sensitive PTY WebSocket, and slots on the Models page with `last_checked_at` (labelled cached when unattached) and optional `expires_at`. Verification: app fixtures for the exact agent and closure, profile drift, missing resolution, task `not_run`, base pi without skills and #93’s ordered skill preview, digest binding, refresh and incomplete selections. Include a check that no sign-in session content reaches logs, the access log or `/live`.
- [ ] 2.2 Show provisioned agents with lineage, spend and running delegated tasks on the Agents graph. Verification: app snapshot tests.

## 3. Acceptance

- [ ] 3.1 On isolated appliance state, have an external agent provision Codex on a ChatGPT subscription (with a worktree mount) and pi on a relayed model, sign in slot 1 via both `macus agents sign-in` (headless CLI) and Waiting for you → Open terminal, run a task in each, confirm copy/snapshot is refused while held, revoke Codex, provision a second Codex agent that starts signed in without inheriting the first agent's skills, hooks, config overrides or transcripts, then revoke both. Verification: hardware acceptance record.
- [ ] 3.2 External orchestration. With the instance agent gateway disabled and no registered model provider, use MCP from the Mac to create or select a plain container and mount a shared worktree. Run a permitted build with a known failure, inspect the output, fix the source through governed file access, rerun successfully and confirm the change on the Mac. Record the mount decision, caller and command outcomes in isolated hardware acceptance.
- [ ] 3.3 Optional delegation. With a local model server registered, use the skill from the Mac to request pi with a writable worktree and an initial task in one provisioning plan. Approve once. Verify provision and mount receipts precede task dispatch, steer by task ID, read the result and review the diff. Record the approval, receipts and model usage in isolated hardware acceptance.
