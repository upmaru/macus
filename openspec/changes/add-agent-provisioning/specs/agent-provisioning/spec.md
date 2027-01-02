# Spec Delta

## ADDED Requirements

### Requirement: Provisioning through MCP

Macus SHALL expose ExOS `agents.provision`, `agents.access.enable`, `agents.access.disable`, `agents.slots.create`, `agents.slots.delete` and `agents.revoke` through its MCP `search` and `execute`, subject to ExOS policy, preserving standard `exos-assertion/1` assertions with the authenticated caller's `principal` unchanged (ExOS resolves any slot owner solely from owner-managed `agents.slots.bindings.*` policy bindings without conferring owner authority). Macus SHALL NOT expose `agents.sign_in.start`, `agents.sign_in.verify` or `agents.provision.resume` in MCP `search` and SHALL refuse them on MCP `execute` before contacting ExOS so attach tokens and owner-only resume inputs never reach or are callable by any MCP caller. A request naming a relayed provider that is not registered and provisioned in Macus SHALL be refused with `provider_not_configured` before it reaches ExOS.

#### Scenario: Sign-in and resume operations refused over MCP

- **WHEN** any MCP caller searches for or attempts to execute `agents.sign_in.start`, `agents.sign_in.verify` or `agents.provision.resume`
- **THEN** `search` omits all three operations and `execute` refuses before contacting ExOS, never issuing an attach token or invoking owner resume.

Macus SHALL forward the optional `toolchain` unchanged through the same checks as the rest of the plan and SHALL refuse unsupported inputs before dispatch. Explicit toolchains SHALL require an owner-issued `toolchains.attach` scope and matching ExOS grant. Builds requiring `toolchains.build` SHALL require that scope and grant too. Neither scope SHALL be added to onboarding or delegation tokens. The implicit agent-only view SHALL confer no standalone attach authority.

#### Scenario: Default delegation

- **WHEN** a caller with only delegation scopes requests pi with an explicit profile
- **THEN** the plan is refused before creation while pi alone remains available without either extra scope when no build grant is needed.

#### Scenario: External agent requests Codex

- **WHEN** an external agent executes `agents.provision` for Codex on a registered OpenAI model
- **THEN** ExOS returns a plan awaiting the owner's approval.

#### Scenario: Unconfigured provider

- **WHEN** the request names a provider the owner has not added
- **THEN** Macus refuses with `provider_not_configured` and ExOS receives nothing.

### Requirement: Provisioning approval

The approval for an `agents.provision` plan SHALL show the program, the model and provider or subscription account (including required provider egress host grants when governed egress is active, and an explicit warning when adopting an existing container in subscription mode that pre-existing container code can read the borrowed slot credential), the instance, the budgets (or `not enforced (subscription)` for subscription mode), any mount (Mac path, destination and access mode), the optional task and working directory, and the requesting agent. When a borrowed slot is signed out, Macus SHALL surface `waiting_for_sign_in` (with its deadline) and SHALL clearly display `unknown` status, `sign_in_timeout`, cancellation, revocation and `reauthorization_failed` outcomes. After `/live` reconnect, Macus SHALL recover execution state by `execution_id`, SHALL match sign-in and terminal outcome events strictly against `{slot_id, holder_uuid, slot_lease_id}` so a late event from a prior holder or lease never clears a current request or presents a `not_run` task as started, and when ExOS reports `waiting_for_sign_in` with `needs_resume_inputs: true` after a restart, Macus (acting as `macus-owner:<uid>` holding `journal.content.read` and the owner's journal reader key) SHALL fetch and decrypt the sealed original plan (including `mount`, `task` and `plan_nonce`) and call `agents.provision.resume` bound to `{execution_id, slot_lease_id}`. When `agents.provision.resume` succeeds before sign-in completes, Macus SHALL keep the execution in `waiting_for_sign_in` and keep the Open terminal action available until sign-in is linked or the execution ends.

#### Scenario: Late sign-in event after revocation or timeout does not clear new request

- **WHEN** `codex-1` times out or is revoked during `waiting_for_sign_in`, a new `codex-2` borrows slot 1 under a new `slot_lease_id`, and a delayed `agent_account_linked` or cancellation for `codex-1`'s lease arrives across reconnect
- **THEN** Macus recovers by `execution_id`, keeps `codex-1`'s outcome and `not_run` task visible, and leaves `codex-2`'s sign-in request intact.

#### Scenario: Post-restart reconnect re-presents approved mount and task before sign-in

- **WHEN** ExOS restarts during `waiting_for_sign_in` on an execution with a mount and initial task and reports `needs_resume_inputs: true` on reconnect **before** the owner has signed in
- **THEN** Macus (as `macus-owner:<uid>` with `journal.content.read`) decrypts the sealed original plan and `plan_nonce` using the owner's journal reader key and submits `agents.provision.resume` bound to `{execution_id, slot_lease_id}`
- **AND** ExOS holds the verified inputs while keeping the execution in `waiting_for_sign_in`, Macus keeps the Open terminal action available, and once the owner completes sign-in ExOS resumes worktree attachment, runner startup and initial task dispatch once.

For every plan Macus SHALL display the base or adopted instance identity and ExOS #24’s resolved `toolchain` including profile name and digest when present, nixpkgs revision, architecture, resolved attributes, closure path, attach method (`view_mount`), required builds and grants. Its `agent` record SHALL show catalogue version, program and exact version, executable path and SHA-256, user, home and skill root. Macus SHALL disable approval for a missing or incomplete resolution, preserve the original preview across refresh and require fresh approval on `resolution_changed`. It SHALL report completed steps and `not_run` for an initial task blocked before dispatch without retrying.

#### Scenario: Profile changes while reviewing

- **WHEN** the owner edits a profile while a plan is pending
- **THEN** Macus retains the displayed resolution and sends only the decision for that execution, step and digest
- **AND** a refusal from ExOS requires a new preview and decision.

### Requirement: Skills on the provisioning approval

For a plan with instance skills (upmaru/macus#93 and upmaru/exos#23), Macus SHALL show the source, original name, revision and digest of every skill in the order resolved by ExOS. The decision SHALL bind to the displayed execution, step and plan digest. A changed selection SHALL require a new preview and approval.

#### Scenario: Review an exact selection

- **WHEN** a source is refreshed while the owner reviews a plan
- **THEN** the sheet still shows the resolved skills from that preview without substituting current search results
- **AND** Macus disables approval if any requested entry or required detail is missing.

#### Scenario: Selection on an older host

- **WHEN** a caller requests a nonempty skill selection on a host without the extension
- **THEN** Macus refuses the request before dispatch instead of dropping the selection.

#### Scenario: Delegation without instance skills

- **WHEN** the owner reviews a pi plan without skills on a host without the skills extension
- **THEN** the existing fields and approval flow remain available without skill permissions.

#### Scenario: Owner reviews

- **WHEN** the owner opens a pending provisioning plan
- **THEN** every listed field is shown before approval.

### Requirement: Sign-in requests

Macus SHALL show each `agents.sign_in_required` event in Waiting for you with the slot, program, account label, holder, `slot_lease_id` and reason (`never_signed_in`, `signed_out`, `auth_failed`, or `expiring_soon`), with one action, Open terminal, AND SHALL provide the headless CLI command in two forms over private `STATE/server/control.sock` as the owner (`macus-owner:<uid>`): `macus agents sign-in <instance|slot> [--verify]` for direct CLI use, and `macus agents sign-in --slot <slot_id> --holder <holder_uuid> --lease <slot_lease_id>` for lease-pinned confirmation. Open terminal SHALL capture the displayed `{slot_id, holder_uuid, slot_lease_id}` before prompting LocalAuthentication, SHALL pass those exact flags to the bundled `macus agents sign-in --slot <slot_id> --holder <holder_uuid> --lease <slot_lease_id>` attached to the app's terminal pane (under the explicit-owner-actions exception in `native-app`), and SHALL forward them over `control.sock` to ExOS `agents.sign_in.start` so ExOS atomically verifies the lease before launching login (refusing any reassignment during confirmation with `lease_changed`, opening no PTY, and requiring a fresh prompt for any replacement holder). Macus SHALL expose NO sign-in route on the published HTTPS gateway and SHALL NOT require native Incus `/1.0` access for either CLI or app sign-in. Over `control.sock`, the Macus server SHALL sign an owner assertion (`agents.sign_in` scope) for ExOS `agents.sign_in.start` and `GET /agents/sign-in/{session_id}/pty` (passing ExOS's single-use attach token in the `x-exos-sign-in-token` header covered by `headers_sha256`, keeping the token memory-only on the server), and the CLI SHALL restore local terminal raw mode on exit, disconnect or signal.

Macus MAY transiently transport opaque raw PTY I/O and resize frames solely for live rendering inside the owner's terminal (CLI TTY or app terminal pane). Macus SHALL NOT parse, inspect, extract links or codes from, display outside the terminal pane, persist, log, record in the gateway access log, or broadcast on `/live` any PTY bytes. Attach tokens SHALL travel in `x-exos-sign-in-token` headers only (never URLs or query strings) and SHALL NOT appear in durable results, recovery payloads, logs, access logs or events. Macus SHALL NOT copy the Mac's own Codex or Claude credentials into an instance and SHALL NOT offer a Claude or ChatGPT sign-in of its own. The Waiting for you Open terminal action SHALL clear for the matching `{slot_id, holder_uuid, slot_lease_id}` when ExOS reports `agent_account_linked`, OR when the matching execution/lease terminates without sign-in (`sign_in_timeout`, cancellation, revocation, deleted holder or `reauthorization_failed`), and SHALL reconcile on `/live` reconnect while keeping the terminal outcome and `not_run` status visible.

#### Scenario: Owner signs in a slot from app or CLI over `control.sock` without native Incus access

- **WHEN** the owner chooses Open terminal on "Sign in Codex · slot 1 (in codex-1)" (capturing `{slot_id, holder_uuid, slot_lease_id}` before LocalAuthentication to launch the bundled `macus agents sign-in` in the terminal pane) or runs `macus agents sign-in codex-1` headlessly, even with native Incus `/1.0` access absent
- **THEN** both use private `control.sock` to pass the expected lease to ExOS `agents.sign_in.start` and attach to ExOS's admitted sensitive PTY WebSocket showing Codex's own device-code login (never a general shell and with no owner-authority route on the published gateway)
- **AND** the request clears only when ExOS verifies status and journals `agent_account_linked` for that exact `slot_lease_id`.

#### Scenario: Slot reassigned during LocalAuthentication opens no PTY

- **WHEN** the owner clicks Open terminal for `{slot_id: slot-1, holder_uuid: codex-1, slot_lease_id: lease-1}` and slot 1 is reassigned to `codex-2` (`lease-2`) while LocalAuthentication is in progress
- **THEN** ExOS refuses `agents.sign_in.start` with `lease_changed`, Macus opens no PTY for `codex-2`, and the owner must confirm the new request explicitly.

#### Scenario: Obsolete Open terminal action dismissed when execution ends without sign-in

- **WHEN** `codex-1`'s `waiting_for_sign_in` execution times out, is cancelled, is revoked, loses its holder, or fails resume reauthorization
- **THEN** Macus removes the Open terminal action for `codex-1`'s `{slot_id, holder_uuid, slot_lease_id}` (including on `/live` reconnect), keeps the terminal outcome and `not_run` task status visible, and leaves any newer request for a different `slot_lease_id` intact.

#### Scenario: No sign-in route exists on the published gateway

- **WHEN** any gateway client or agent bearer token requests a sign-in path on the published HTTPS gateway
- **THEN** the gateway answers `404` without issuing an attach token or contacting ExOS.

#### Scenario: Nothing kept and attach token excluded from URLs and logs

- **WHEN** the owner completes `claude auth login` in a sign-in session over the sensitive PTY WebSocket
- **THEN** raw PTY frames render live in the owner's terminal only, and Macus's logs, access log, durable store and `/live` topics contain no PTY bytes and no attach token
- **AND** disconnecting, expiring, replaying a token, or revoking the holder while attached terminates cleanly and restores CLI terminal settings.

#### Scenario: Reused slot

- **WHEN** an external agent provisions a second Codex agent after the first was revoked
- **THEN** no sign-in request appears, because the new agent borrows the signed-in slot (with prior holder skills, hooks, `.claude.json` and transcripts scrubbed by ExOS).

### Requirement: Slots

`macus agents slot create <program> [--label]`, `macus agents slot delete <slot>`, `macus agents slot bind|unbind|bindings`, `macus agents sign-in <instance|slot> [--verify]` and `macus agents sign-in --slot <slot_id> --holder <holder_uuid> --lease <slot_lease_id>` SHALL execute the corresponding ExOS operations as the owner over `STATE/server/control.sock`, and the Models page SHALL list slots with program, label, holder, state (including `quarantined`), `last_checked_at` (labelled as cached when unattached) and optional `expires_at`.

#### Scenario: Delete a held slot

- **WHEN** the owner deletes a slot that an agent holds
- **THEN** ExOS refuses and the CLI reports the holder.

### Requirement: External orchestration through MCP

Macus SHALL expose governed container create, mount, command and file operations to an authorized external principal through MCP. The caller SHALL be able to drive a plain container with the instance agent gateway disabled and no model provider configured. Macus SHALL forward the caller's identity to ExOS for each decision.

#### Scenario: Work in a plain container

- **WHEN** an external agent creates or selects a plain container, mounts a worktree, runs a permitted build and receives a failure
- **THEN** it can inspect the result, edit the source through governed file access, rerun the build and see the successful result without provisioning an instance agent.

#### Scenario: Direct exec requires its own grant

- **WHEN** an external caller with only the onboarding delegation profile requests a governed command
- **THEN** execution is refused and the container runs no command.

### Requirement: Delegation through MCP

Macus SHALL expose ExOS `instance.mounts.add`, `instance.mounts.remove`, `agents.tasks.start`, `agents.tasks.send`, `agents.tasks.interrupt` and `agents.tasks.get` through its MCP `search` and `execute`. For standalone `instance.mounts.add` and the optional `mount` of an `agents.provision` request, Macus SHALL accept a Mac path, map it to a share-relative source with the rules it applies to Docker bind mounts, and refuse a path outside every share, one reached through a symbolic link that leaves its share, or a relative or non-normalized path, before anything reaches ExOS.

#### Scenario: Delegate from a shared worktree

- **WHEN** Claude on the Mac creates `/Users/me/src/app-pi-1` inside the share `src`, then requests pi on `local-spark` in a new instance with that worktree mounted writable at `/work` and an initial task in that directory
- **THEN** the owner sees one plan listing the Mac path, the instance path, the program, the model and the task
- **AND** after one approval ExOS provisions pi, mounts the worktree, and starts the task. Claude can steer and read its result using the returned task ID through `agents.tasks.*`.

#### Scenario: Folder outside the shares

- **WHEN** an outside agent asks to mount `/Users/me/Documents/taxes`
- **THEN** Macus refuses before ExOS receives anything.

### Requirement: Delegation skill

Macus SHALL ship a `macus-delegate` skill and SHALL provide `macus skill install claude|codex [--dir PATH] [--force]` and `macus skill show`. The skill SHALL explain that an outside agent can drive a plain container directly under its own grants. For optional delegation it SHALL describe the provisioning steps, a task brief template and error handling, and SHALL choose models only from `models.providers.list`, naming no model of its own. Installing SHALL happen only when the owner runs the command, SHALL replace an unmodified older copy, and SHALL leave a modified copy in place unless `--force` is given. Macus's test suite SHALL fail if the skill names an operation, argument or error that Macus `search` does not expose.

#### Scenario: Local helper without ExOS

- **WHEN** the owner runs `macus skill show` or `macus skill install codex` while ExOS is unavailable
- **THEN** Macus uses the packaged helper without contacting ExOS, changing any instance skill or granting any scope
- **AND** help distinguishes these commands from the optional `macus skills` inventory and source commands.

#### Scenario: Install for Claude Code

- **WHEN** the owner runs `macus skill install claude`
- **THEN** `~/.claude/skills/macus-delegate/SKILL.md` exists, and Claude Code asked to "hand the flaky test fix to pi" follows the skill's steps.

#### Scenario: Recommendation from the owner's providers

- **WHEN** the skill runs with `local-spark` serving `qwen4-35b-a3b` and an Anthropic API provider registered
- **THEN** it suggests `local-spark` for a bounded task with a test command, and follows the developer's instruction when they name a different provider.

#### Scenario: Owner edited the skill

- **WHEN** the owner changed their installed copy and runs `macus skill install claude` after an upgrade
- **THEN** Macus leaves the copy unchanged and says how to replace it with `--force`.

### Requirement: Provisioned agents on the Agents graph

The Agents graph SHALL show each provisioned agent with its program, model or subscription account, spend today, home instance and requesting agent, and SHALL show a running delegated task on the edge between the requesting agent and the provisioned agent.

#### Scenario: Lineage

- **WHEN** Claude on the Mac provisions pi in `agents-sandbox/pi-1`
- **THEN** the graph shows pi homed in `pi-1` with a requested-by link to Claude.

### Requirement: Revocation

`macus agents revoke <instance>` SHALL execute `agents.revoke` as the owner, ending the instance agent's MCP access and model access and releasing its slot.

#### Scenario: Revoke

- **WHEN** the owner revokes `agents-sandbox/codex-1`
- **THEN** its relay and MCP requests fail and its slot shows as free on the Models page.
