# Let the app answer the requests of agents

## Why

On the exOS route the owner has to answer when an agent wants a project or a container. For a container there are five minutes. The present plans answer only in a terminal, and nothing tells the owner that somebody waits.

On 30 December 2026 the owner accepted the plan for it in the app, by merging [upmaru/opsmaru-desktop#122](https://github.com/upmaru/opsmaru-desktop/pull/122). The rules and plans here do not allow three parts of it. This change alters them and says what Macus has to build. It has no code.

Two gaps were found since then, and they belong together:

- **A yes proves only the account** ([#196](https://github.com/upmaru/macus/issues/196)). An agent in a terminal runs under the owner's account and could approve its own request.
- **A project is known only by its name** ([#199](https://github.com/upmaru/macus/issues/199)). A project can be replaced under the same name, and a yes meant for the first could reach the second.

They are planned here and not in a change of their own, because this change already owns the form of an answer, the live topic, the revision of a request and the rule about Touch ID.

## What Changes

- **The app may answer through its bundled `macus`,** with fixed commands and only after a press of the owner. The same way lets it open, change and close projects. The app itself has no question for Touch ID.
- **A yes needs a person at the Mac.** `macus` has macOS ask for Touch ID or the password, for the app and the terminal alike. The server checks a signature over exactly this action, with the request, the project, the agent or the access that it is about, and uses it once. A no needs nothing. This follows the recommendations. [The choices are still open](design.md#what-the-owner-still-has-to-choose).
- **A project is known by its installation, number and revision,** in the topic, in the details, and in each change. A change that was meant for an earlier project or an earlier state changes nothing.
- **A new read-only topic on `/live`** says what waits, which projects there are and how agents work. It has no text of an agent and no address of a repository. Only the credential of the owner opens it.
- **The app may show the details of one waiting request,** as long as the owner has it open. They come through the same `macus` and never through the gateway.
- **A refused request gets its amounts** in the history, once exOS reports them. The task for that is in upmaru/exos.

## Not in this change

- Turning on automatic approval in the app, or changing a normal there other than with an answer.
- What an agent sent, and the result of anything that has ended.
- Answering over the gateway, `/mcp` or `/live`.
- The screens. They are in upmaru/opsmaru-desktop.
- The switch of agents to exOS. It does not wait for the app, because the owner can answer in a terminal. It does wait for the confirmation (tasks 1.3, 2.3 to 2.6 and 3.5).
- A wall between two programs of the same account. The [design](design.md#11-what-it-does-not-stop) says what stays possible.
- A yes over SSH or from another computer, if the owner chooses as recommended.

## Capabilities

### New Capabilities

- `owner-confirmation`: what needs a person at the Mac, what their signature covers, how the server checks it and when it ends.

### Modified Capabilities

- `native-app`: the boundary of the app allows answers and projects through the bundled `macus`.
- `app-onboarding`: the list of what the app may run gets these commands.
- `server-gateway`: a new topic with a credential of its own, which names the installation and the number and revision of each project.
- `exos-relay`: the way of a preview to the app, reads as the owner for the topic, the confirmation before an approval, and the number and revision of a project. Corrected directly in [`route-workloads-through-exos`](../route-workloads-through-exos/specs/exos-relay/spec.md) and [`add-agent-repo-projects`](../add-agent-repo-projects/specs/exos-relay/spec.md), which are not archived yet.
- `policy-drafts`: `macus` asks before a widening draft, and not the app. Corrected directly in [`add-policy-drafts`](../add-policy-drafts/specs/policy-drafts/spec.md).

## Impact

- **Rules:** the paragraph about the app in `AGENTS.md`, and the same rule in `openspec/config.yaml`. The [design](design.md#texts) proposes the words. They are merged. The confirmation needs no other words there.
- **Server and CLI:** one topic, and a fixed `--json` form of commands that [`add-agent-repo-projects`](../add-agent-repo-projects/design.md) and `route-workloads-through-exos` plan anyway.
- **The Mac:** a key in the Secure Enclave, and one file that belongs to root, written once by the owner with `sudo`. Installing and starting Macus stay without `sudo`.
- **`macus`** uses LocalAuthentication and CryptoKit of macOS for the question. The server uses neither.
- **The app** in upmaru/opsmaru-desktop: its plan has a question of its own for Touch ID. That goes away, and it sends and compares the new values.
- **Not changed:** native `/1.0`, `/mcp`, gateway trust, the control socket's permissions and the guest.
