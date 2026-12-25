# Proposal

## Why

A person who opens `Macus.app` on a Mac without Macus has to leave it, open a terminal and run `macus start`, which can take minutes while it downloads and boots the appliance. To connect their own agent they then need a bearer token, an MCP client configured with that token as a header, and the gateway's self-signed certificate trusted by that client. Each step is documented, but together they lose people before anything works. Claude Code and Codex reject the certificate unless it is added as a trusted authority by hand, so a copied URL is not enough.

This change turns that into a guided first run that ends with the owner's own agent (Claude Code, Codex or another MCP client) connected to Macus.

## Versions

- **First version (this change's tasks).** Set up Macus from the app and connect the owner's own agent. It needs no exOS operation, no delegated agent and no model server.
- **Later version (design decision 11).** The model server step, `macus models add`, the delegation skill, the `delegation` profile and `add-agent-provisioning` acceptance 3.3. These wait for `add-model-providers`, `add-agent-provisioning` and exOS. Nothing in the first version depends on them, and no task here covers them.

## What Changes in the first version

- **First-run onboarding in the app.** When the default state has never been set up, the app shows four steps: Welcome, Set up, Connect and Ready. It runs nothing and writes nothing until the owner clicks.
- **Setup with a progress bar.** The app runs its bundled `macus start` and shows an overall bar with the time left, and every stage with a plain explanation, its state, how long it took, the download's bytes and speed, and the guest phase during first boot. A failure names the stage, keeps all data and offers Try Again.
- **Setup survives the app.** `macus start` gains `--progress json` and `--progress-file PATH`. The app starts it detached with progress written to a file in the state directory, so quitting the app neither stops setup nor loses its progress, and the app picks it up again when reopened. The app still never opens `runtime.sock`.
- **A plan before anything happens.** `macus start --plan [--json]` reports the download, the resources, the state directory and the stages without changing anything.
- **Connect.** The app's own enrollment (`add-native-app`) and the command line tool link (`add-app-distribution`).
- **An MCP bridge for agents.** `macus mcp --token-file PATH` is a stdio MCP server that forwards each message to the gateway's `/mcp` with pinned TLS and the bearer token from the file. Agents connect with one command and need no certificate setup, and the token never passes through the clipboard.
- **Agent client tokens.** `macus mcp client add claude|codex|<name>` issues a token, writes it owner-only to `STATE/clients/<name>.token`, revokes the client's previous token, and prints the command for that agent. `macus mcp client remove <name>` revokes it. By default the agent may only look. `--allow-changes`, a switch in the app, lets that one agent also change instances and run commands in them (design decision 8, decided by the owner on 2026-12-26).
- **Ready.** Tabs for Claude Code, Codex and other MCP clients, each with the command to add Macus and a first request to try. The app never edits another program's configuration.
- **Rules.** `AGENTS.md` and `openspec/config.yaml` allow the app to run its own bundled `macus`, each time after an explicit owner action, for the first version's actions only.

## Where it is built

| Part | Repository |
| --- | --- |
| `macus start --plan`, `--progress json`, `--progress-file`, recorded plan and progress examples | `upmaru/macus` |
| `macus mcp`, `macus mcp client`, the agent client record in the server store | `upmaru/macus` |
| Rules, the assembled app and hardware acceptance | `upmaru/macus` |
| Welcome, Set up, Connect and Ready, and the adapter that runs the bundled `macus` | `upmaru/opsmaru-desktop`, under its own OpenSpec change |

## Prerequisites

Checked against the source on 2026-12-26, with Macus at `31c535a` and the desktop revision it pins, `298f0f6`.

| Prerequisite | State | What is missing for the first version |
| --- | --- | --- |
| `add-server-store`: store, bearer tokens, control socket | Met (tasks 1 to 4 and 5.2) | The **agent client** record. The change describes its state graph, but there is no table, schema or `/control` route for it. Task 3.2 here adds them. |
| `add-server-store` 5.1: collecting setup history | Open, not blocking | The server still reads an older provisional line format and skips the new lines. Until 5.1 is done, earlier runs stay in `STATE/setup/pending/`. |
| `add-app-distribution` 2 and 3: bundle layout, `--without-client`, `services inspect` and `remove`, `--client-fingerprint` | Met | Nothing. |
| `add-app-distribution` 4.2: location check | Built and shown in opsmaru-desktop | Checks of every refused location in the packaged app. |
| `add-app-distribution` 4.3: installation detection | Built and shown in opsmaru-desktop, on a click | Checks of every result in the packaged app. |
| `add-app-distribution` 4.4: Set Up | Not built | opsmaru-desktop has a typed `start` request that no screen offers. It runs `start` as a child that is cancelled with its window, with plain progress. The detached run in decision 3 replaces it. |
| `add-app-distribution` 4.5: command line tool | Not built | All of it. Without it, the commands on Ready name the bundled executable's full path. |
| `add-native-app` 4.4 and 4.5: the app's identity and enrollment | Built in opsmaru-desktop, pinned in Macus, and checked on isolated hardware | Recording that evidence in `add-native-app`, whose boxes are still open. |

`add-model-providers` and `add-agent-provisioning` are **not** prerequisites of the first version. Signing, notarization and the DMG (`add-app-distribution` 1.3 and 6) are needed to give the app to other people, not to build or test this flow.

## Capabilities

### New Capabilities

- `app-onboarding`: the first-run flow, setup progress and recovery, Connect, Ready and the app's use of its bundled `macus`.
- `mcp-bridge`: the stdio bridge, agent client tokens and the limits on their scopes.

### Modified Capabilities

- `startup-bootstrap`: the start plan and machine-readable progress events, optionally written to a file.

## Impact

- **CLI:** `macus start --plan`, `macus start --progress json --progress-file`, `macus mcp`, `macus mcp client add|remove|list`. `macus start` without the new options is unchanged.
- **Server:** the agent client record and its `/control` routes.
- **App:** the onboarding screens. No new access to private sockets, Virtualization.framework or other programs' files. Connecting the app and pairing an agent need no Opsmaru sign-in and no registration of the Mac.
- **Rules:** `AGENTS.md` and `openspec/config.yaml`.
