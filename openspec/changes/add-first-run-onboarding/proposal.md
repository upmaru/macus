# Proposal

## Why

An external MCP client on the Mac can drive governed work in plain containers under owner-authorized grants. Onboarding connects the client with the narrower delegation profile for the optional workflow of handing a task to pi. Connecting a client today takes several terminal steps, starting with `macus start`, which can run for minutes while it downloads and boots the appliance, then a bearer token, an MCP client configured with the token as a header, and the gateway's self-signed certificate trusted by that client. Each step is documented, but together they lose developers before the first delegation. Claude Code and Codex reject the certificate unless the developer adds it as a trusted authority by hand, so a copied URL is not enough.

`add-app-distribution` already lets `Macus.app` run its bundled `macus start` for an explicit owner action and show its progress. This change turns that into a first-run flow that ends with the agent connected.

## What Changes

- Use the Macus build of `upmaru/opsmaru-desktop` for the local first-run flow. Macus owns the helper, progress format and installed acceptance. Connecting the app and pairing an agent work without signing in to Opsmaru or registering the Mac.

- **First-run onboarding in the app.** When the default state has no installation, the app shows four steps: Welcome, Set up, Connect and Ready. Nothing happens before the owner clicks Set Up.
- **Setup with a progress bar.** The app runs its bundled `macus start` and shows an overall progress bar with the time left, and every stage with a plain explanation of what it does: its state, how long it took, the download's bytes and speed, and the guest phase during first boot. A failure names the stage, keeps all data and offers Try Again, which resumes at that stage.
- **Setup survives the app.** `macus start` gains `--progress json` and `--progress-file PATH`. The app starts it detached with progress written to a file in the state directory, so quitting the app neither stops setup nor loses its progress, and the app picks it up again when reopened. The app still never opens `runtime.sock`.
- **Connect.** The app's own enrollment (`add-native-app`), the command line tool link (`add-app-distribution`), and an optional model server on the Mac or the owner's network, added through the bundled `macus models add` after a reachability check.
- **An MCP bridge for agents.** `macus mcp --token-file PATH` is a stdio MCP server that forwards each message to the gateway's `/mcp` with pinned TLS and the bearer token from the file. Agents connect with one command, need no certificate setup, and the token never passes through the clipboard.
- **Agent client tokens.** `macus mcp client add claude|codex|<name>` issues a token with the `delegation` scope profile, writes it owner-only to `STATE/clients/<name>.token`, revokes the client's previous token, and prints the command for that agent. `macus mcp client remove <name>` revokes it.
- **Ready.** Tabs for Claude Code, Codex and other MCP clients. Each agent tab shows the command to add Macus and `macus skill install` for the delegation skill. Copy issues the client's token first if it has none. The app never edits another program's configuration.
- **Rules.** `AGENTS.md` lists the bundled-`macus` actions the app may run for the owner, adding model-server registration and agent client tokens to those in `add-app-distribution`.

## Capabilities

### New Capabilities

- `app-onboarding`: the first-run flow, setup progress and recovery, Connect and Ready.
- `mcp-bridge`: the stdio bridge, agent client tokens and the `delegation` scope profile.

### Modified Capabilities

- `startup-bootstrap`: machine-readable progress events, optionally written to a file.

## First release

This change is part of the first release (`add-agent-provisioning`, design decision 9).

## Impact

- **Prerequisites:** `add-app-distribution` (bundled `macus`, Set Up, the command line tool), `add-native-app` (enrollment, the app's boundary), `add-model-providers` (`macus models add`) and `add-agent-provisioning` (the delegation skill).
- **CLI:** `macus start --progress json --progress-file`, `macus start --plan`, `macus mcp`, `macus mcp client add|remove|list`.
- **App:** the onboarding screens. No new access to private sockets, Virtualization.framework or other programs' files.
- **Rules:** `AGENTS.md` and `openspec/config.yaml`.
