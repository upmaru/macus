# Proposal

## Why

The owner should be able to ask the agent they already use, Claude Code or Codex on the Mac, to write policy ("let agents in agents-sandbox create containers, never privileged ones, and never read .env files") and then see and approve the result in `Macus.app`, instead of writing owner grants by hand. ExOS adds policy drafts that an agent proposes and only a designated owner applies (upmaru/exos#13, `add-policy-drafts`). Macus has to expose the proposing side to agents, show drafts to the owner as they change, and carry the owner's decision without giving any gateway credential the power to apply.

## What Changes

- **Agents propose through `/mcp`.** ExOS's `policy.get` and `policy.drafts.*` appear in Macus `search` and run through `execute` for tokens with `policy.read` and `policy.propose`. The `delegation` profile (the later version of `add-first-run-onboarding`, its decision 11) gains both. Nothing on `/mcp` can apply a draft.
- **The owner decides locally.** `macus policy drafts list|show|apply|reject` reaches ExOS over the server's control socket as the designated owner. Both decisions bind the draft ID, revision and digest the owner saw. No gateway route applies or rejects a draft, and no token scope allows it.
- **The Policy page shows drafts live.** A `policy` topic on `/live` pushes the active owner-grant revision and open drafts with ExOS's diff, widening marks and refusals. The page shows each draft as a diff over the current grants, marks widening entries before the agent's explanations, and updates as the agent revises it.
- **Apply and Reject from the app.** Both buttons run the bundled `macus policy drafts apply|reject`, like the app's other owner actions (`add-app-distribution` decision 4). A draft with widening entries needs Touch ID or the login password. `macus` asks for it and not the app, if the owner chooses as recommended in [`allow-app-agent-requests`](../allow-app-agent-requests/design.md#what-the-owner-still-has-to-choose).
- **Delegation skill.** The skill tells agents to draft policy when the owner asks, to read `policy.get` first, and to say that the owner applies it in Macus.

## Capabilities

### New Capabilities

- `policy-drafts`: exposing drafts to agents, the owner's decision path and the Policy page's draft view.

### Modified Capabilities

None in main specs. Builds on `add-native-app` (Policy page), `add-app-distribution` (bundled `macus`), the later version of `add-first-run-onboarding` (`delegation` profile) and `add-agent-provisioning` (the skill).

## First release

Not required for delegation to pi, but small once ExOS drafts exist. It follows the first release unless ExOS `add-policy-drafts` lands with it.

## Impact

- **CLI:** `macus policy drafts …` and `macus policy show`.
- **Server:** the `policy` live topic and owner-principal assertions for apply and reject over the server's control socket only.
- **App:** the draft view on the Policy page and the two decision buttons. The app's earlier edit buttons on the Policy page are replaced by this flow.
- **Rules:** `AGENTS.md` adds deciding policy drafts to the app's bundled-`macus` actions.
