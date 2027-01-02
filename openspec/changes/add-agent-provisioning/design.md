# Design

## Context

ExOS runs `agents.provision` as one plan: create or adopt an instance, borrow a sign-in slot in subscription mode, enable agent access, attach the model grant, and raise a sign-in request if the slot is signed out (upmaru/exos#13). Instance agents then use the local agent gateway and never call Macus. Macus serves external agents' MCP and relays ExOS events on `/live` (macus#86).

## Goals

- An external agent can ask for a pi, Codex or Claude Code agent with a chosen model in one call.
- A developer can delegate from Claude Code or Codex on the first try, with a skill that knows the steps.
- The owner approves once and sees exactly what will be created and spent.
- Subscription sign-in is done by the owner in the official program, once per slot, never through Macus.

## Non-Goals

- Running agents inside the Mac.
- Storing, reading or forwarding subscription credentials, sign-in links or codes in Macus.
- Offering a Claude or ChatGPT sign-in of Macus's own.
- Standing grants for provisioning without approval (later).

## Decisions

### 1. ExOS operations, surfaced as they are

Macus adds no provisioning logic of its own. `agents.*` are ExOS operations; Macus search merges them like any other ExOS operation and execute forwards them with standard `exos-assertion/1` assertions carrying the authenticated caller's `principal` unchanged (no custom assertion claims), **except** `agents.sign_in.start`, `agents.sign_in.verify` and `agents.provision.resume`, which are excluded from MCP `search` and refused by MCP `execute` so ephemeral sign-in attach tokens and owner-only resume calls never reach any MCP caller. ExOS retains the authenticated caller as `requested_by` and resolves its slot owner (`macus-owner:<uid>`) solely from ExOS's owner-managed slot bindings (`agents.slots.bindings.*`, default unbound, never conferring owner authority). Macus checks that a relayed provider in the request is registered and provisioned, returning `provider_not_configured` otherwise, so the plan sheet never offers an unusable model.

### 2. The plan sheet

The approval shows: program, model and provider (or subscription account, with required provider egress host grants when governed instance egress is active, and a prominent warning when adopting an existing container in subscription mode that pre-existing container code can read the borrowed slot credential), new or existing instance, budget per day and total for relayed models (or `not enforced (subscription)` for subscription mode, where non-null relay budgets are refused by ExOS with `unsupported_for_subscription`), any mount (Mac path, container path and access mode), the optional task and working directory, and the requesting agent. When a borrowed subscription slot is signed out, the execution status shows `waiting_for_sign_in` (alongside its deadline) and handles `unknown` status, `sign_in_timeout`, cancellation, revocation and `reauthorization_failed`. On `/live` reconnect, Macus recovers execution state by `execution_id` and matches `agents.sign_in_required` / `agent_account_linked` and terminal outcome events strictly to `{slot_id, holder_uuid, slot_lease_id}` so a late event from a prior holder or lease never clears a current request or marks a `not_run` task as started. If ExOS restarted during `waiting_for_sign_in` and reports `needs_resume_inputs: true`, Macus — acting as the policy-designated owner principal `macus-owner:<uid>` holding `journal.content.read` and the owner's Keychain journal reader key (requiring ExOS `add-execution-journal` tasks 2.3, 5.1 and 6.1 plus Macus reader-key custody) — fetches and decrypts the sealed original provisioning plan (including `mount`, `task` and `plan_nonce`) and calls `agents.provision.resume` with `{execution_id, slot_lease_id, plan, plan_nonce}`. When called before sign-in completes, ExOS validates and holds the inputs in memory, clears `needs_resume_inputs`, and keeps the execution parked in `waiting_for_sign_in` with the **Open terminal** action still available until the owner finishes sign-in.

[ExOS #24](https://github.com/upmaru/exos/pull/24) supplies the runtime even when the caller omits `toolchain`. Show the base or adoption identity and the exact ExOS `toolchain` preview including profile name and digest when present, nixpkgs revision, architecture, resolved attributes, closure path, attach method (`view_mount`), required builds and grants. Show its `agent` record with catalogue version, program and exact version, executable path and SHA-256, user, home and skill root. Keep that preview bound to the execution, step and plan digest. Block incomplete previews. A changed resolution needs fresh approval.

Forward an optional tool list or profile unchanged alongside skills, with the usual provider checks and Mac path mapping. Explicit toolchains require a separately issued `toolchains.attach` scope and matching grant. Any required build also needs `toolchains.build` on both sides. Neither joins the delegation profile. ExOS alone resolves and attaches the view before boot, isolates any slot, installs skills, configures access and model, checks sign-in and mounts the approved worktree before runner and task startup. Preserve receipts and report pre-dispatch failures with task `not_run` without retrying.

When [ExOS #23](https://github.com/upmaru/exos/pull/23) advertises the optional `skills` input, [Macus #93](https://github.com/upmaru/macus/pull/93) forwards the original selection through the same provider and mount checks. Show the ordered `{source, name, revision, digest}` entries from the ExOS preview. Bind the decision to that execution, step and plan digest. Never rebuild the selection from a live search. A missing or incomplete preview for requested skills blocks approval. Plans without skills keep their existing approval flow. Omit empty selections when talking to a host without the extension and refuse nonempty selections before dispatch.

### 3. Sign-in requests and slots

Anthropic forbids third-party developers to offer Claude.ai login or to "collect, store, or intermediate Claude.ai credentials or session tokens". OpenAI documents device-code sign-in for the Codex CLI and treats `auth.json` as a password. So Macus stays out of sign-in credentials entirely:

- `agents.sign_in_required` events arrive over `/live` and appear in Waiting for you with the slot, program, account label, holder, `slot_lease_id` and reason (`never_signed_in`, `signed_out`, `auth_failed`, or `expiring_soon` only when a non-refreshable session expiry is within seven days).
- **One owner-only path over `control.sock` for both CLI and App (no owner-authority gateway routes, no native Incus access):**
  - **Headless CLI** (`macus agents sign-in <instance|slot> [--verify]`, or lease-bound `macus agents sign-in --slot <slot_id> --holder <holder_uuid> --lease <slot_lease_id>`): talks to the Macus server over private `STATE/server/control.sock` (peer UID = owner). The Macus server signs an owner assertion (`macus-owner:<uid>`, scope `agents.sign_in`) to ExOS `agents.sign_in.start` carrying the expected `{slot_id, holder_uuid, slot_lease_id}` (so ExOS atomically refuses any reassignment with `lease_changed` before launching login) and opens ExOS's admitted `GET /agents/sign-in/{session_id}/pty` WebSocket (passing ExOS's single-use attach token in the `x-exos-sign-in-token` header covered by `headers_sha256`, never in URLs), relaying opaque raw PTY frames and resize events to the local terminal in raw mode (always restoring terminal mode on exit, disconnect or signal). Optional explicit verification (`--verify`) calls ExOS `agents.sign_in.verify` over the same `control.sock` path.
  - **`Macus.app` (bundled `macus` child PTY, matching `add-policy-drafts`):** clicking **Open terminal** on a `Waiting for you` request captures the displayed `{slot_id, holder_uuid, slot_lease_id}` **before** prompting LocalAuthentication (Touch ID or login password) and launches the bundled `macus agents sign-in --slot <slot_id> --holder <holder_uuid> --lease <slot_lease_id>` attached directly to the app's terminal pane (forwarding keyboard input and window resize to that child PTY), under the explicit-owner-actions exception in `add-native-app/specs/native-app/spec.md` (and `add-app-distribution` task 1.1). If the slot was reassigned during confirmation, ExOS refuses with `lease_changed`, no PTY opens for the replacement holder, and the owner must confirm the new request explicitly. No sign-in route is exposed on the published HTTPS gateway, no token or certificate scope maps to the owner principal, and neither CLI nor App needs native Incus `/1.0` access.
- **Implementable terminal privacy boundary:** Macus transiently transports opaque raw PTY I/O and resize frames solely for live rendering inside the owner's terminal (CLI TTY or app terminal pane). Macus never parses, inspects, extracts links or codes from, displays outside the terminal pane, persists, logs, records in the gateway access log, or broadcasts on `/live` any PTY bytes. Attach tokens travel in `x-exos-sign-in-token` headers only (never URLs) and never appear in durable results, recovery responses, logs, access logs or events.
- ExOS runs only the verified official interactive login (`codex login --device-auth`; `claude auth login` or `/login` — never a general `su -l` shell and never `claude setup-token`, which prints an env-var token without persisting `.credentials.json` to disk).
- **Clearing Waiting for you:** The **Open terminal** action clears for the matching `{slot_id, holder_uuid, slot_lease_id}` when ExOS journals `agent_account_linked`, OR when the matching execution/lease ends without sign-in (`sign_in_timeout`, cancellation, revocation, deleted holder or `reauthorization_failed`), and is reconciled on `/live` reconnect — keeping the terminal outcome and `not_run` status visible while ensuring a delayed cancellation or link event for an earlier lease never clears a newer request.
- ExOS keeps instance skills separate from reusable sign-in slots (even when a new holder requests no skills), retains only verified regular pure-credential files (`auth.json` or `.credentials.json`, never `.claude.json`) while scrubbing all other entries on release and before borrow (quarantining the slot on failure), refuses every direct operation on `agent-auth-slot-*` volumes by default (`slot_volume_reserved`), begins refusing all native HTTP `/1.0/instances/{name}/files` and `/sftp` sessions before closing pre-existing SFTP sessions and attaching a slot (`slot_attached`), enforces active slot paths as mandatory `no_access` exclusions in the governed launcher, and refuses snapshot/copy while a slot is held (`slot_attached`) while stripping slot devices on copy/restore. Macus never accesses either volume.
- Slots are listed on the Models page with program, label, holder, state (including `quarantined`), `last_checked_at` (explicitly shown as cached when `holder` is null) and optional `expires_at`. `macus agents slot create`, `macus agents slot delete`, `macus agents slot bind|unbind|bindings` and `macus agents sign-in` use the owner-only `STATE/server/control.sock` from `add-server-store` to execute the ExOS operations as the owner.

### 4. Why not copy the Mac's credentials

Codex and Claude Code subscription credentials are OAuth tokens with rotating refresh tokens. A copy used in an instance would invalidate the Mac's own sign-in or be invalidated by it, and would spread a personal credential into instance storage. Each slot signs in on its own and is lent to one container at a time; revoking an agent releases its slot without signing it out.

### 5. Agents graph

Provisioned agents appear as agents homed in their instance, with program, model or account, spend today, and a requested-by link to the external agent that asked. Their activity arrives on the same `activity` topics as other agents.

### 6. Revocation

`macus agents revoke <instance>` executes `agents.revoke` as the owner. The app shows revoke as the CLI command, consistent with its read-only boundary.

### 7. External orchestration and delegation

An outside agent can create or select a plain container, independently mount its worktree and call governed commands and file operations through Macus. Macus forwards the external principal and exposes the outcomes so the caller can choose the next operation. The owner authorizes the relevant ExOS grants separately. The onboarding delegation profile alone does not authorize direct exec. No model discovery, runner or instance agent gateway participates in this path.

- **Mounts.** Both standalone `instance.mounts.add` and the mount in `agents.provision` accept a Mac path from an outside agent. Macus maps it with `map_bind_source` (macus `add-docker-engine`, decision 6) to the source relative to `/mnt/tama-shares` and forwards that. Folders outside every share, symbolic links leaving a share and non-normalized paths are refused before ExOS sees them. The plan sheet shows the Mac path, the instance path and whether it is writable.
- **Tasks.** `agents.tasks.*` are forwarded like other ExOS operations. `agents.tasks.get` long-polls for up to 30 seconds, so an outside agent waits in one call instead of polling.
- **One approval for delegation.** Forward one pi `agents.provision` with the mapped mount and initial task. ExOS binds the inputs to the approval, provisions pi, mounts the worktree and starts the task when ready. Macus reports the execution and task IDs for recovery and steering. A failed mount leaves the task unstarted.
- **Shown to the owner.** The Agents graph draws a running task on the edge from the outside agent to the pi agent, with its state, and the activity panel shows the task's progress.

### 8. Delegation skill

The MCP surface is only `search` and `execute`, so an outside agent has to discover the delegation steps and their order. A skill gives it that once, in the developer's own tool.

- **What it says.** When to consider delegating (a bounded task with a command that checks it), the steps (create a git worktree inside a share, list providers, request pi with the mount and initial task in one provisioning plan, wait with `agents.tasks.get`, steer when the work drifts, review the diff and run the checks, commit, unmount, remove the worktree), a template for the task brief (goal, files, the check to run, when to stop and report), and what to do on `agent_busy`, `provider_busy` and `runner_disconnected`.
- **Models from the owner's setup.** The skill names no model. It reads `models.providers.list` and suggests a provider from what the owner registered: local servers such as Qwen4 35B-A3B on a DGX Spark for bounded, checkable work, a cloud API when the owner prefers. The developer's own instructions (their `CLAUDE.md` or `AGENTS.md`) override every suggestion.
- **Installation.** The skill ships inside the Macus package. `macus skill install claude` writes it to `~/.claude/skills/macus-delegate/`, `macus skill install codex` to Codex's user skills folder, and `--dir` to any folder. `macus skill show` prints it for owners who manage skills themselves. Installing never runs at setup or upgrade by itself. An unmodified older copy is replaced; a copy the owner changed is left alone with a message unless `--force` is given.
- **Command names.** Singular `macus skill install` and `macus skill show` work offline for the packaged helper. Plural `macus skills` belongs to #93 and manages ExOS sources and inventory. Installing the local helper grants no skill permissions.
- **Kept honest.** A check in Macus's test suite fails if the skill names an operation, argument or error that Macus `search` does not expose.
- The app does not install the skill; it is a CLI step the owner runs.

### 9. First release

- **In:** `add-server-store`; `add-model-providers`; `add-batch-execute`; the later version of `add-first-run-onboarding` (its decision 11), which still needs its own tasks; tasks 1.1 (pi only), 1.4, 1.5, 2.1 (plan sheet) and 2.2 here; acceptance 3.2 (direct) and 3.3 (delegated).
- **Before:** the first version of `add-first-run-onboarding`: setup from the app and the owner's own agent connected, without delegation.
- **After:** Codex and Claude Code provisioning, sign-in requests and slots (tasks 1.2, 1.3, the sign-in and slot parts of 2.1, and acceptance 3.1). The Models page shows no slot section until slots land.

## Risks

- **Phishing through sign-in.** An agent could print a convincing fake link in the terminal. Mitigation: Macus never presents links as its own; the owner signs in only on the provider's site, and the program's own status command, not the terminal, decides whether a slot is signed in.
- **Subscription use limits.** Plans assume ordinary, individual use. Mitigation: the plan sheet labels subscription mode as the owner's own account, and API-key mode stays the default for unattended or parallel work.
- **Writes reach the Mac.** A writable mount lets the delegated agent change files on the Mac. Mitigation: owner approval for writable mounts, one worktree per task, and the outside agent reviews before merging.
- **A stale skill.** A skill that lags Macus would teach wrong calls. Mitigation: it ships with the package, the suite checks it against `search`, and `macus skill install` replaces unmodified copies.
- **Approval fatigue.** Provisioning always needs approval at first. Standing grants are a later change.

## Migration

None.

## Open Questions

- Whether Waiting for you should also notify through macOS notifications for sign-in requests.
