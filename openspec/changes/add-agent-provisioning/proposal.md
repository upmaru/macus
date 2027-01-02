# Proposal

## Why

An external agent working through Macus `/mcp` sometimes wants a helper that lives next to the code: a pi, Codex or Claude Code agent inside an instance, on a model the owner chooses. upmaru/exos#13 adds the `agents.*` operations that provision such agents as one approved plan, and sign-in slots for programs that use a ChatGPT or Claude subscription instead of an API key. Macus has to surface those operations to external agents and show the owner what needs them: approvals, slots that need signing in, and the agents themselves.

## What Changes

- **Provisioning through MCP.** ExOS `agents.provision`, `agents.access.enable|disable`, `agents.slots.create|delete` and `agents.revoke` appear in Macus `search` and run through `execute`, so an external agent can request a program, a provider and model (with a budget) or a subscription account, an instance and an optional mount and initial task. `agents.sign_in.start`, `agents.sign_in.verify` and `agents.provision.resume` are excluded from MCP `search` and refused by MCP `execute` so attach tokens and owner-only resume inputs never reach or are callable by any MCP caller.
- **External orchestration through MCP.** An external principal can create or select a plain container, independently mount a shared worktree and run governed command and file operations. The caller decides the next step from each result. The instance needs no runner, local agent gateway or configured model provider.
- **Optional delegation through MCP.** For pi the caller can submit one `agents.provision` request with the worktree mount and an initial task. After approval ExOS provisions the agent, attaches the mount and starts the task. The caller steers and retrieves the result through `agents.tasks.*`.
- **Delegation skill.** Macus ships `macus-delegate`, a skill for Claude Code and Codex installed with `macus skill install claude|codex`. It teaches the steps (worktree, provision with mount and initial task, steer, review, clean up), how to write a task brief, and how to pick a model from the owner's own providers through `models.providers.list`. It recommends; the developer decides what to delegate.
- **Mac paths for mounts.** An outside agent names a Mac folder; Macus maps it to the share path with the same `map_bind_source` rules as Docker bind mounts and refuses folders outside the owner's shares.
- **One approval.** The owner approves the provisioning plan where approvals are shown, with the resolved agent and toolchain from [ExOS #24](https://github.com/upmaru/exos/pull/24), model, instance, budget, requested mount and initial task on one sheet.
- **Optional instance skills.** [Macus #93](https://github.com/upmaru/macus/pull/93) extends the approval sheet with the skills resolved by [ExOS #23](https://github.com/upmaru/exos/pull/23). Neither extension is required for base pi delegation or the local `macus-delegate` helper.
- **Sign-in requests.** `agents.sign_in_required` appears in Waiting for you as, for example, "Sign in Codex · slot 1 (in codex-1)". Both the headless CLI (`macus agents sign-in <instance|slot>`) and the app's **Open terminal** action (running the bundled `macus agents sign-in` inside its terminal pane after LocalAuthentication, following the same single `control.sock` owner path as `add-policy-drafts`, with no owner-authority gateway routes and no native Incus access) execute `agents.sign_in.start` over private `STATE/server/control.sock` and attach to ExOS's admitted sensitive PTY WebSocket running only the official program's own interactive login. The owner finishes it in their own browser. Macus transiently transports opaque raw PTY frames to the owner's terminal only and never parses, extracts, logs, access-logs, broadcasts or persists PTY bytes or attach tokens.
- **Slots.** The owner signs in once per slot, and later agents borrow a signed-in slot. `macus agents slot create <program> [--label]`, `macus agents slot delete <slot>`, `macus agents slot bind|unbind|bindings` and `macus agents sign-in <instance|slot>` manage them headlessly over `control.sock`; the Models page lists them with their holder, state (including `quarantined`), last check timestamp and optional expiry.
- **Agents graph.** Provisioned agents show their program, model or subscription account, spend, home instance and the agent that requested them, and a running delegated task shows on the edge between the two agents.
- **Revocation.** `macus agents revoke <instance>` revokes MCP access and model access and releases the agent's slot for the next agent.

## First release

The first release qualifies direct orchestration and optional delegation to pi. Delegation includes `add-model-providers`, `add-batch-execute`, the later version of `add-first-run-onboarding` (its design decision 11: the model server step, the delegation skill and the `delegation` profile), delegation through MCP, the delegation skill, the plan sheet, and pi on the Agents graph. Codex and Claude Code agents, sign-in requests and slots follow with the matching ExOS work (upmaru/exos#13, `add-agent-delegation` decision 7). Design decision 9 lists the tasks. The first version of `add-first-run-onboarding` (setup and agent connection from the app) ships before this release and does not wait for it.

## Capabilities

### New Capabilities

- `agent-provisioning`: provisioning through MCP, approval presentation, sign-in requests, the Agents graph entries and revocation.

### Modified Capabilities

None.

## Impact

- **Prerequisites:** Direct orchestration uses macus#86 stage 1, the governed Incus create, command and file capabilities in ExOS, and share mounts. Delegation also needs the instance agent gateway in upmaru/exos#13, the agent view in upmaru/exos#24 and `add-model-providers`. The app's bundled `macus` sign-in action depends on `add-app-distribution` task 1.1 updating `AGENTS.md` and `openspec/config.yaml`. Post-restart `agents.provision.resume` recovery additionally depends on ExOS `add-execution-journal` tasks 2.3 (sealed content), 5.1 (journal content read route) and 6.1 (`journal.content.read` grant for `macus-owner:<uid>`), plus Macus's owner journal reader key custody.
- **App:** shows sign-in requests, slots and provisioned agents. Explicit owner-confirmed sign-in runs the bundled `macus agents sign-in` over private `control.sock` attached to the app's terminal pane (matching `add-policy-drafts` under a narrow `native-app` exception), with no owner-authority gateway routes and no native Incus `/1.0` dependency.
- **Identity, bindings, credentials and terms:** Macus preserves standard `exos-assertion/1` assertions with the authenticated caller's principal unchanged, and slot borrowing relies on owner-managed ExOS policy bindings (`agents.slots.bindings.*`, default unbound). Macus never parses, extracts, logs, access-logs, broadcasts or persists subscription credentials, PTY bytes or attach tokens, never copies the Mac's own Codex or Claude credentials into an instance, and never offers a Claude or ChatGPT sign-in of its own. This follows the providers' published terms summarised in upmaru/exos#13, design decision 6.
