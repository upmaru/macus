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

Macus adds no provisioning logic of its own. `agents.*` are ExOS operations; Macus search merges them like any other ExOS operation and execute forwards them. Macus forwards the caller's verified principal alongside its owning person principal binding so ExOS can enforce person-scoped slot ownership when an external agent on the owner's Mac requests subscription mode. Macus checks that a relayed provider in the request is registered and provisioned, returning `provider_not_configured` otherwise, so the plan sheet never offers an unusable model.

### 2. The plan sheet

The approval shows: program, model and provider (or subscription account, with required provider egress host grants when governed instance egress is active), new or existing instance, budget per day and total for relayed models (or `not enforced (subscription)` for subscription mode, where non-null relay budgets are refused by ExOS with `unsupported_for_subscription`), any mount (Mac path, container path and access mode), the optional task and working directory, and the requesting agent. If a borrowed subscription slot is signed out, the execution status shows `waiting_for_sign_in` until sign-in is verified.

[ExOS #24](https://github.com/upmaru/exos/pull/24) supplies the runtime even when the caller omits `toolchain`. Show the base or adoption identity and the exact ExOS `toolchain` preview including profile name and digest when present, nixpkgs revision, architecture, resolved attributes, closure path, attach method (`view_mount`), required builds and grants. Show its `agent` record with catalogue version, program and exact version, executable path and SHA-256, user, home and skill root. Keep that preview bound to the execution, step and plan digest. Block incomplete previews. A changed resolution needs fresh approval.

Forward an optional tool list or profile unchanged alongside skills, with the usual provider checks and Mac path mapping. Explicit toolchains require a separately issued `toolchains.attach` scope and matching grant. Any required build also needs `toolchains.build` on both sides. Neither joins the delegation profile. ExOS alone resolves and attaches the view before boot, isolates any slot, installs skills, configures access and model, checks sign-in and mounts the approved worktree before runner and task startup. Preserve receipts and report pre-dispatch failures with task `not_run` without retrying.

When [ExOS #23](https://github.com/upmaru/exos/pull/23) advertises the optional `skills` input, [Macus #93](https://github.com/upmaru/macus/pull/93) forwards the original selection through the same provider and mount checks. Show the ordered `{source, name, revision, digest}` entries from the ExOS preview. Bind the decision to that execution, step and plan digest. Never rebuild the selection from a live search. A missing or incomplete preview for requested skills blocks approval. Plans without skills keep their existing approval flow. Omit empty selections when talking to a host without the extension and refuse nonempty selections before dispatch.

### 3. Sign-in requests and slots

Anthropic forbids third-party developers to offer Claude.ai login or to "collect, store, or intermediate Claude.ai credentials or session tokens". OpenAI documents device-code sign-in for the Codex CLI and treats `auth.json` as a password. So Macus stays out of sign-in entirely:

- `agents.sign_in_required` events arrive over `/live` and appear in Waiting for you with the slot, program, account label, holder and reason (`never_signed_in`, `signed_out`, `auth_failed`, or `expiring_soon` only when a non-refreshable session expiry is within seven days).
- **ExOS-owned sensitive PTY WebSocket (CLI + App).** Both the headless CLI command `macus agents sign-in <instance|slot>` (over `STATE/server/control.sock` as the owner, putting the local terminal in raw mode with resize forwarding) and the app's **Open terminal** action execute `agents.sign_in.start`, receive the short-lived, single-use attach descriptor for ExOS's sensitive PTY WebSocket (`GET /agents/sign-in/{session_id}/pty`), and attach directly to that session rather than opening a general `su -l` shell. ExOS runs only the verified official interactive login (`codex login --device-auth`; `claude auth login` or `/login` — never `claude setup-token`, which prints an env-var token without persisting `.credentials.json` to disk). The owner follows the link the program prints, in their own browser, and pastes a code if the program asks. This preserves Macus's headless-first boundary (and Linux/Omacus parity). Macus proxies raw PTY frames only and does not parse, extract links from, log, access-log, broadcast on `/live` or keep the terminal stream.
- The request clears when ExOS's status adapter confirms an authenticated subscription session (on session close or `agents.sign_in.verify`) and journals `agent_account_linked`.
- ExOS keeps instance skills separate from reusable sign-in slots (even when a new holder requests no skills), scrubs non-credential files (transcripts, hooks, settings overrides) on release and before borrow without reading credential bytes, and refuses snapshot/copy while a slot is held (`slot_attached`) while stripping slot devices on copy/restore. Macus never accesses either volume.
- Slots are listed on the Models page with program, label, holder, state, `last_checked_at` (explicitly shown as cached when `holder` is null) and optional `expires_at`. `macus agents slot create`, `macus agents slot delete` and `macus agents sign-in` use the owner-only `STATE/server/control.sock` from `add-server-store` to execute the ExOS operations as the owner.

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

- **In:** `add-server-store`; `add-model-providers`; `add-batch-execute`; `add-first-run-onboarding`; tasks 1.1 (pi only), 1.4, 1.5, 2.1 (plan sheet) and 2.2 here; acceptance 3.2 (direct) and 3.3 (delegated).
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
