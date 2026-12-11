# Proposal

## Why

An external agent working through Macus `/mcp` sometimes wants a helper that lives next to the code: a pi, Codex or Claude Code agent inside an instance, on a model the owner chooses. upmaru/exos#13 adds the `agents.*` operations that provision such agents as one approved plan, and a sign-in flow for programs that use a ChatGPT or Claude subscription instead of an API key. Macus has to surface those operations to external agents and show the owner what needs them: approvals, sign-in links and the agents themselves.

## What Changes

- **Provisioning through MCP.** ExOS `agents.provision`, `agents.access.enable|disable`, `agents.sign_in.start` and `agents.revoke` appear in Macus `search` and run through `execute`, so an external agent can request a program, a provider and model or a subscription account, an instance and a budget.
- **One approval.** The owner approves the provisioning plan where approvals are shown, with the program, model, instance and budget on one sheet.
- **Sign-in requests.** `agents.sign_in_required` appears in Waiting for you with **Open sign-in**, which opens the allowlisted verification URL in the owner's browser and shows the code, and **Open terminal** for programs that ask for a pasted code. Macus refuses to open a URL whose host is not on the program's allowlist.
- **Agents graph.** Provisioned agents show their program, model or subscription account, spend, home instance and the agent that requested them.
- **Revocation.** `macus agents revoke <instance>` revokes MCP access, model access and the stored subscription sign-in.

## Capabilities

### New Capabilities

- `agent-provisioning`: provisioning through MCP, approval presentation, sign-in requests, the Agents graph entries and revocation.

### Modified Capabilities

None.

## Impact

- **Prerequisites:** macus#86 (`route-workloads-through-exos`), upmaru/exos#13 (`add-agent-gateway`) and `add-model-providers`.
- **App:** shows sign-in requests and provisioned agents. Opening a link in the browser and typing in the instance terminal are the only actions, within the app's existing boundary.
- **Credentials:** Macus never reads, stores or copies subscription tokens, and never copies the Mac's own Codex or Claude credentials into an instance.
