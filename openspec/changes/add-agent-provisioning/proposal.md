# Proposal

## Why

An external agent working through Macus `/mcp` sometimes wants a helper that lives next to the code: a pi, Codex or Claude Code agent inside an instance, on a model the owner chooses. upmaru/exos#13 adds the `agents.*` operations that provision such agents as one approved plan, and sign-in slots for programs that use a ChatGPT or Claude subscription instead of an API key. Macus has to surface those operations to external agents and show the owner what needs them: approvals, slots that need signing in, and the agents themselves.

## What Changes

- **Provisioning through MCP.** ExOS `agents.provision`, `agents.access.enable|disable`, `agents.sign_in.start`, `agents.slots.create|delete` and `agents.revoke` appear in Macus `search` and run through `execute`, so an external agent can request a program, a provider and model or a subscription account, an instance and a budget.
- **Delegation through MCP.** ExOS `instance.mounts.add|remove` and `agents.tasks.start|send|interrupt|get` appear in Macus MCP. An outside agent prepares work on the Mac (a git worktree per task), mounts it, provisions or starts a pi agent on a chosen model, starts the task, steers it and reads the result, all from its own MCP session; the setup can be one batch with one approval.
- **Delegation skill.** Macus ships `macus-delegate`, a skill for Claude Code and Codex installed with `macus skill install claude|codex`. It teaches the steps (worktree, mount, provision, start, steer, review, clean up), how to write a task brief, and how to pick a model from the owner's own providers through `models.providers.list`. It recommends; the developer decides what to delegate.
- **Mac paths for mounts.** An outside agent names a Mac folder; Macus maps it to the share path with the same `map_bind_source` rules as Docker bind mounts and refuses folders outside the owner's shares.
- **One approval.** The owner approves the provisioning plan where approvals are shown, with the program, model, instance and budget on one sheet.
- **Sign-in requests.** `agents.sign_in_required` appears in Waiting for you as, for example, "Sign in Codex · slot 1 (in codex-1)". Its one action is **Open terminal**, which attaches the instance terminal to the official program's own login. The owner finishes it in their own browser. Macus never reads, shows, opens or keeps the sign-in link, code or credential.
- **Slots.** The owner signs in once per slot, and later agents borrow a signed-in slot. `macus agents slot create <program> [--label]` and `macus agents slot delete <slot>` manage them; the Models page lists them with their holder and state.
- **Agents graph.** Provisioned agents show their program, model or subscription account, spend, home instance and the agent that requested them, and a running delegated task shows on the edge between the two agents.
- **Revocation.** `macus agents revoke <instance>` revokes MCP access and model access and releases the agent's slot for the next agent.

## First release

Delegation to pi is the first release: `add-model-providers`, `add-batch-execute`, `add-first-run-onboarding` (setup and agent connection from the app), delegation through MCP, the delegation skill, the plan sheet, and pi on the Agents graph. Codex and Claude Code agents, sign-in requests and slots follow with the matching ExOS work (upmaru/exos#13, `add-agent-delegation` decision 7). Design decision 9 lists the tasks.

## Capabilities

### New Capabilities

- `agent-provisioning`: provisioning through MCP, approval presentation, sign-in requests, the Agents graph entries and revocation.

### Modified Capabilities

None.

## Impact

- **Prerequisites:** macus#86 (`route-workloads-through-exos`), upmaru/exos#13 (`add-agent-gateway`) and `add-model-providers`.
- **App:** shows sign-in requests, slots and provisioned agents. Typing in the instance terminal is its only action here, within the app's existing boundary.
- **Credentials and terms:** Macus never reads, stores, forwards or copies subscription credentials or sign-in links, never copies the Mac's own Codex or Claude credentials into an instance, and never offers a Claude or ChatGPT sign-in of its own. This follows the providers' published terms summarised in upmaru/exos#13, design decision 6.
