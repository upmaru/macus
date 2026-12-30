# Let the app answer the requests of agents

## Why

On the exOS route the owner has to answer when an agent wants a project or a container. For a container there are five minutes. The present plans answer only in a terminal, and nothing tells the owner that somebody waits.

On 30 December 2026 the owner accepted the plan for it in the app, by merging [upmaru/opsmaru-desktop#122](https://github.com/upmaru/opsmaru-desktop/pull/122). The rules and plans here do not allow three parts of it. This change alters them and says what Macus has to build. It has no code.

## What Changes

- **The app may answer through its bundled `macus`,** with fixed commands and only after a press of the owner. The same way lets it open, change and close projects. The app asks for Touch ID or the password of the Mac before a yes.
- **A new read-only topic on `/live`** says what waits, which projects there are and how agents work. It has no text of an agent and no address of a repository. Only the credential of the owner opens it.
- **The app may show the details of one waiting request,** as long as the owner has it open. They come through the same `macus` and never through the gateway.
- **A refused request gets its amounts** in the history, once exOS reports them. The task for that is in upmaru/exos.

## Not in this change

- Turning on automatic approval in the app, or changing a normal there other than with an answer.
- What an agent sent, and the result of anything that has ended.
- Answering over the gateway, `/mcp` or `/live`.
- The screens. They are in upmaru/opsmaru-desktop.
- The switch of agents to exOS. It does not wait for this change, because the owner can answer in a terminal.

## Capabilities

### Modified Capabilities

- `native-app`: the boundary of the app allows answers and projects through the bundled `macus`.
- `app-onboarding`: the list of what the app may run gets these commands.
- `server-gateway`: a new topic with a credential of its own.
- `exos-relay`: the way of a preview to the app, and reads as the owner for the topic. Corrected directly in [`route-workloads-through-exos`](../route-workloads-through-exos/specs/exos-relay/spec.md), which is not archived yet.

## Impact

- **Rules:** the paragraph about the app in `AGENTS.md`, and the same rule in `openspec/config.yaml`. The [design](design.md#texts) proposes the words. This pull request does not change either file.
- **Server and CLI:** one topic, and a fixed `--json` form of commands that [`add-agent-repo-projects`](../add-agent-repo-projects/design.md) and `route-workloads-through-exos` plan anyway.
- **Not changed:** native `/1.0`, `/mcp`, gateway trust, the control socket's permissions and the guest.
