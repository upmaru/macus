# Design

## Context

ExOS runs `agents.provision` as one plan: create or adopt an instance, borrow a sign-in slot in subscription mode, enable agent access, attach the model grant, and raise a sign-in request if the slot is signed out (upmaru/exos#13). Instance agents then use the local agent gateway and never call Macus. Macus serves external agents' MCP and relays ExOS events on `/live` (macus#86).

## Goals

- An external agent can ask for a pi, Codex or Claude Code agent with a chosen model in one call.
- The owner approves once and sees exactly what will be created and spent.
- Subscription sign-in is done by the owner in the official program, once per slot, never through Macus.

## Non-Goals

- Running agents inside the Mac.
- Storing, reading or forwarding subscription credentials, sign-in links or codes in Macus.
- Offering a Claude or ChatGPT sign-in of Macus's own.
- Standing grants for provisioning without approval (later).

## Decisions

### 1. ExOS operations, surfaced as they are

Macus adds no provisioning logic of its own. `agents.*` are ExOS operations; Macus search merges them like any other ExOS operation and execute forwards them. Macus checks only that a relayed provider in the request is registered and provisioned, returning `provider_not_configured` otherwise, so the plan sheet never offers an unusable model.

### 2. The plan sheet

The approval shows: program, model and provider (or subscription account), new or existing instance, budget per day and total, the optional task, and the requesting agent.

### 3. Sign-in requests and slots

Anthropic forbids third-party developers to offer Claude.ai login or to "collect, store, or intermediate Claude.ai credentials or session tokens". OpenAI documents device-code sign-in for the Codex CLI and treats `auth.json` as a password. So Macus stays out of sign-in entirely:

- `agents.sign_in_required` events arrive over `/live` and appear in Waiting for you with the slot, program, account label, holder and reason (never signed in, signed out, or expiring within seven days).
- **Open terminal** executes `agents.sign_in.start` and attaches the instance terminal to the session ExOS opens with the official program's login. The owner follows the link the program prints, in their own browser, and pastes a code if the program asks. This is owner input to the instance terminal, which the app already allows. Macus does not parse the terminal stream, extract links from it or keep it.
- The request clears when ExOS journals `agent_account_linked`.
- Slots are listed on the Models page with program, label, holder, state and expiry. `macus agents slot create` and `macus agents slot delete` execute the ExOS operations as the owner.

### 4. Why not copy the Mac's credentials

Codex and Claude Code subscription credentials are OAuth tokens with rotating refresh tokens. A copy used in an instance would invalidate the Mac's own sign-in or be invalidated by it, and would spread a personal credential into instance storage. Each slot signs in on its own and is lent to one container at a time; revoking an agent releases its slot without signing it out.

### 5. Agents graph

Provisioned agents appear as agents homed in their instance, with program, model or account, spend today, and a requested-by link to the external agent that asked. Their activity arrives on the same `activity` topics as other agents.

### 6. Revocation

`macus agents revoke <instance>` executes `agents.revoke` as the owner. The app shows revoke as the CLI command, consistent with its read-only boundary.

### 7. Delegation

The main use is an outside agent handing work to a pi agent on the owner's own model server (upmaru/exos#13, `add-agent-delegation`).

- **Mounts.** `instance.mounts.add` accepts a Mac path from an outside agent. Macus maps it with `map_bind_source` (macus `add-docker-engine`, decision 6) to the source relative to `/mnt/tama-shares` and forwards that. Folders outside every share, symbolic links leaving a share and non-normalized paths are refused before ExOS sees them. The plan sheet shows the Mac path, the instance path and whether it is writable.
- **Tasks.** `agents.tasks.*` are forwarded like other ExOS operations. `agents.tasks.get` long-polls for up to 30 seconds, so an outside agent waits in one call instead of polling.
- **One batch.** The outside agent can send the mount, provisioning and task start as one `execute` batch (macus `add-batch-execute`), so the owner approves once.
- **Shown to the owner.** The Agents graph draws a running task on the edge from the outside agent to the pi agent, with its state, and the activity panel shows the task's progress.

## Risks

- **Phishing through sign-in.** An agent could print a convincing fake link in the terminal. Mitigation: Macus never presents links as its own; the owner signs in only on the provider's site, and the program's own status command, not the terminal, decides whether a slot is signed in.
- **Subscription use limits.** Plans assume ordinary, individual use. Mitigation: the plan sheet labels subscription mode as the owner's own account, and API-key mode stays the default for unattended or parallel work.
- **Writes reach the Mac.** A writable mount lets the delegated agent change files on the Mac. Mitigation: owner approval for writable mounts, one worktree per task, and the outside agent reviews before merging.
- **Approval fatigue.** Provisioning always needs approval at first. Standing grants are a later change.

## Migration

None.

## Open Questions

- Whether Waiting for you should also notify through macOS notifications for sign-in requests.
