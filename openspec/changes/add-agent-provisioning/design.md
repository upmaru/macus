# Design

## Context

ExOS runs `agents.provision` as one plan: create or adopt an instance, create its auth volume in subscription mode, enable agent access, attach the model grant and start sign-in (upmaru/exos#13). Instance agents then use the local agent gateway and never call Macus. Macus serves external agents' MCP and relays ExOS events on `/live` (macus#86).

## Goals

- An external agent can ask for a pi, Codex or Claude Code agent with a chosen model in one call.
- The owner approves once and sees exactly what will be created and spent.
- Subscription sign-in needs only the owner's browser, never a copied credential.

## Non-Goals

- Running agents inside the Mac.
- Storing subscription credentials in Macus.
- Standing grants for provisioning without approval (later).

## Decisions

### 1. ExOS operations, surfaced as they are

Macus adds no provisioning logic of its own. `agents.*` are ExOS operations; Macus search merges them like any other ExOS operation and execute forwards them. Macus checks only that a relayed provider in the request is registered and provisioned, returning `provider_not_configured` otherwise, so the plan sheet never offers an unusable model.

### 2. The plan sheet

The approval shows: program, model and provider (or subscription account), new or existing instance, budget per day and total, the optional task, and the requesting agent.

### 3. Sign-in requests

- `agents.sign_in_required` events arrive over `/live` and appear in Waiting for you with the instance, program, account kind, code and expiry.
- **Open sign-in** opens the URL in the owner's default browser after checking its host against the same per-program allowlist ExOS uses. A non-allowlisted host is refused and reported.
- **Open terminal** opens the instance terminal on the login session, so the owner can paste a code. This is owner input to the instance terminal, which the app already allows.
- When ExOS journals `agent_account_linked`, the request clears and the agent shows its linked account.

### 4. Why not copy the Mac's credentials

Codex and Claude Code subscription credentials are OAuth tokens with rotating refresh tokens. A copy used in an instance would invalidate the Mac's own sign-in or be invalidated by it, and would spread a personal credential into instance storage. Each instance signs in on its own, and revoking it removes only its sign-in.

### 5. Agents graph

Provisioned agents appear as agents homed in their instance, with program, model or account, spend today, and a requested-by link to the external agent that asked. Their activity arrives on the same `activity` topics as other agents.

### 6. Revocation

`macus agents revoke <instance>` executes `agents.revoke` as the owner. The app shows revoke as the CLI command, consistent with its read-only boundary.

## Risks

- **Phishing through sign-in.** An agent could try to make a malicious link look like a sign-in. Mitigation: allowlists in both ExOS and Macus, and links open only on the owner's click.
- **Approval fatigue.** Provisioning always needs approval at first. Standing grants are a later change.

## Migration

None.

## Open Questions

- Whether Waiting for you should also notify through macOS notifications for sign-in requests.
