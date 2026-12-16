# Design

## Context

`add-app-distribution` puts the runtime inside `Macus.app` and lets the app run its bundled `macus` for explicit owner actions (its decision 4), including Set Up (`macus start --without-client`) with progress. The app process itself never uses Virtualization.framework, never opens `runtime.sock` or `incus.sock`, and reads the runtime through the gateway (`add-native-app`). It already reads owner-local files in the state directory, such as `server/endpoint.json` and the access log.

`macus start` runs its stages in the client process under the bootstrap lock: preflight, acquisition (the download), verification, preparation and service activation run in `macus start` itself; runtime creation, provisioning and readiness are reported from the runtime through `GET /runtime/progress` once the server is up (`StartupCoordinator`). Its progress reaches stderr as text (`--progress auto|plain|none`).

An MCP client reaches Macus today with the endpoint, a bearer token from `macus server token issue` and the gateway certificate trusted as an authority (`docs/mcp.md`).

```
Macus.app                                   macus (bundled, detached)           runtime
  Welcome ── macus start --plan --json ──▶  plan (changes nothing)
  Set Up  ── macus start --without-client
             --progress json
             --progress-file STATE/setup/progress.jsonl ─▶ stages ─────────────▶ create, boot
  Setting up ◀── tails progress.jsonl ◀──── events, result line
  Connect  ── enrollment (add-native-app), CLI link, macus models add --check
  Ready    ── macus mcp client add claude ─▶ STATE/clients/claude.token
             shows: claude mcp add macus -- macus mcp --token-file …

Claude Code ── stdio ──▶ macus mcp ── pinned TLS + bearer ──▶ gateway /mcp
```

## Goals

- From opening the app to a connected agent without a terminal, except pasting one command into the agent's own CLI.
- Setup progress the owner understands: what each stage does, how far along it is, roughly how long is left.
- Quitting the app, sleeping or a failed stage never loses setup state or data.
- No new authority for the app beyond named owner actions through its bundled `macus`.

## Non-Goals

- Writing another program's configuration (`~/.claude`, `~/.codex`, editor settings). The app shows commands; the owner runs them.
- A GUI for everything `macus` does. Changing providers, policy and budgets stays in `macus` and later changes.
- Onboarding for a Homebrew installation. Its owner runs `macus start`; the app, if installed, is a client and skips to Connect.

## Decisions

### Client and product responsibilities

The shared Rust and GPUI Kit workspace owns Welcome, Set up, Connect and Ready. Its Macus adapter checks the supported helper contract before dispatching a named owner action. Unknown versions fail with a compatibility diagnostic before any mutation. Macus supplies recorded plan and progress fixtures, runs detached setup, and verifies recovery using the pinned client. On relaunch the client resumes observing the original setup without starting another one.

Label the local machine and state directory on review. Connect enrolls the app for local workload access and guides agent pairing. Keep optional central sign-in and host registration outside this flow. A central session or outage cannot change which local installation receives an action.

### 1. When onboarding appears

The app uses `add-app-distribution`'s installation detection for the default state:

- **None:** the full flow, starting at Welcome.
- **Served by this bundle and ready:** no onboarding. If the app has not enrolled, Overview offers Connect as today.
- **Served by another installation** (Homebrew or another copy): Connect and Ready only, because setup belongs to that installation.

The flow can be reopened from the Help menu ("Connect an Agent…"), which opens Ready.

### 2. Welcome reads a plan

`macus start --plan --json` reports what `start` would do for a state without doing any of it: whether an appliance must be downloaded and its size, whether one is cached, the CPUs, memory and disk of the default configuration, the state directory, and the stages it would run. Welcome shows these figures, so the app hardcodes none of them. `--plan` takes no lock, writes nothing and fails only on preflight errors, which Welcome shows before Set Up.

### 3. Setup outlives the app

- `macus start --progress json` writes one JSON object per line instead of text: `operation_id`, `stage`, `state`, `elapsed_seconds`, and when known `completed_bytes`, `total_bytes`, `detail`, `error_code` and `expected_reboot`, the fields of `StartupProgressEvent`. `--progress-file PATH` writes those lines to a file instead of stderr.
- The file starts with a header line (`{"setup":1,"run_id":"…","pid":…,"started_at":…,"build":…}`) and ends with a result line (`{"result":"ready"|"failed"|"interrupted","exit":n,"error_code":…}`) written when `start` exits for any reason it can handle. It is created owner-only (`0600`) inside `STATE/setup/` (`0700`) with a fresh UUID `run_id`. The writer holds the bootstrap lock through the final line. Before replacement, under that lock, atomically move the previous canonical file into the owner-only `STATE/setup/pending/<run_id>.jsonl` for `add-server-store`. If preservation fails, leave it intact and refuse replacement. The server can collect a completed run even if it started while setup was running.
- The app starts its bundled `macus start --without-client --progress json --progress-file STATE/setup/progress.jsonl` in a new session (`POSIX_SPAWN_SETSID`), with stdin from `/dev/null` and stdout and stderr appended to `STATE/setup/start.log`. Quitting the app, or the app crashing, sends it no signal and breaks no pipe it writes to.
- The app follows the file by tailing it, as it tails the access log. On launch it reads the file: a result line shows the result; no result line and a live writer matching the header `pid` and start time means setup is still running and the app follows it; no result line and no such process means the run ended without one (sleep, power loss, a kill), shown as interrupted with Try Again.
- The app never opens `runtime.sock`. The later stages already come from the runtime through `macus start`'s own `GET /runtime/progress` polling, so they reach the file like the others.

### 4. What the progress shows

- **Steps:** the stages from the plan, in order. Titles and one-sentence explanations are the app's own words ("Download the exOS appliance: a small NixOS-based system with Incus, ZFS and QEMU…"). `client_setup` appears only when the app did not pass `--without-client`.
- **State:** pending, active (spinner, elapsed time), complete (duration), skipped ("Already done", for example a cached appliance), failed.
- **Detail:** the download's bytes, speed and time left from `completed_bytes`/`total_bytes`; the guest phase during first boot from `detail`, with `readableDetail`'s wording.
- **Overall bar:** stages are weighted by typical duration (constants in the app, tuned from hardware acceptance records), with the download weighted by its measured bytes. The time left is labelled "about" and never counts backwards past zero; when a stage overruns, the estimate grows rather than lying.

### 5. Failure and retry

A `failed` event or result shows the failed stage expanded with the runtime's last error and what was kept: the download, the disk and any Incus data, as the project requires. Finished steps collapse to their titles. **Try Again** runs the same command again; `start` is already repeatable and reports finished stages as skipped, so the bar resumes where it stopped. **Copy Diagnostics** copies `macus runtime status --json` and the last 200 lines of `start.log`, only when clicked. Nothing is sent anywhere.

### 6. Connect

- **Let this app see your instances** is required: the app's own enrollment from `add-native-app`, decision 6. Continue stays disabled until it succeeds.
- **Command line tool:** `add-app-distribution`'s link action, so agents can find `macus` for the bridge. If another `macus` is already on the PATH, the app says which one and the commands on Ready name the bundled executable's full path instead.
- **Model server (optional):** name, URL, model and how many requests at a time. **Check and Add** runs the bundled `macus models add NAME --kind local --base-url URL --models MODEL --max-concurrency N --check` (`add-model-providers`). `--check` resolves the name under the local-network rule and asks the server for its models before saving anything. Skip leaves providers for later.

### 7. The MCP bridge

- `macus mcp --token-file PATH [--state DIR]` speaks MCP over stdio: one JSON-RPC message per line on stdin and stdout.
- For each message it sends `POST /mcp` to the gateway found in `STATE/server/endpoint.json`, with the pinned certificate and TLS 1.3 exactly as the `macus` CLI does, and the bearer token read from the file for that request. A JSON reply becomes one line on stdout; an event-stream reply becomes one line per message; a notification's `202` writes nothing.
- It handles up to eight requests at once, keeps the 1 MiB body limit locally, adds no tools of its own and changes no message. It never logs bodies; stderr carries only connection diagnostics.
- When the gateway is unreachable or its endpoint changes, it re-reads `endpoint.json` and answers that request with a JSON-RPC error whose data code is `macus_unavailable`, then keeps running. An expired, revoked or unknown token gives `token_invalid`, with the command that renews it.
- It refuses to start if the token file is not a regular file owned by the user with mode `0600`, so a token that other users could read is never used.

### 8. Agent client tokens and the `delegation` profile

- `macus mcp client add NAME [--expires-in DURATION]` issues a token through the same owner-local issuance as `macus server token issue`, with principal `agent:NAME`, the `delegation` profile and a default expiry of 90 days. It writes the secret atomically to `STATE/clients/NAME.token` (`0600`, directory `0700`) and records the client (token ID, scopes, expiry, never the secret) as a governed agent client in the server store (`add-server-store`). If the client already had a token, that token is revoked after the new file is in place.
- It prints the command for that agent. Known names: `claude` prints `claude mcp add macus -- macus mcp --token-file …`; `codex` prints `codex mcp add macus -- macus mcp --token-file …`. Any other name prints the bridge command alone. `--json` prints the same fields.
- `macus mcp client remove NAME` revokes the token, moves the client to `removed` and deletes the token file. `macus mcp client list` shows names, scopes and expiry.
- The base `delegation` profile is a fixed list: `runtime.read`, `incus.read`, and the ExOS grants an outside agent needs to delegate (`models.read`, `instance.mounts`, `agents.provision`, `agents.tasks`), as `search` names them. It never includes `runtime.write`, `runtime.delete`, `incus.write`, `incus.exec`, `incus.delete` or any `incus.native.*` scope. At issuance or rotation, include `policy.read` and `policy.propose` when `add-policy-drafts` is enabled. Independently include `sites.preview` when `add-network-map` previews are enabled. Changing either setting leaves existing tokens unchanged. Preview access also requires a current ExOS grant. The optional `skills.read` and `skills.install` scopes in [Macus #93](https://github.com/upmaru/macus/pull/93) require explicit owner issuance via `macus server token issue --scope` and matching ExOS grants. Neither onboarding nor client rotation adds them. No bearer scope permits source mutations. New instances and writable mounts still need the owner's approval under ExOS policy.

### 9. Ready

Tabs for Claude Code, Codex and Other MCP client.

- **Agent tabs:** "Add Macus to …" with the command from decision 8 and Copy; "Install the delegation skill" with `macus skill install claude|codex` and Copy; a first request to try. Copy runs `macus mcp client add` first when that client has no token file, so a token exists only once the owner chose that agent. The secret never reaches the clipboard: the command names the file.
- **Other MCP client:** the endpoint, **Issue Token…** (bundled `macus server token issue` with the `delegation` profile, shown once in a sheet), and the certificate path with Reveal, for clients that speak HTTP directly.
- **Open Macus** ends the flow at Overview.

### 10. The app's authority

`AGENTS.md` lists the bundled-`macus` actions the app may run, each only on an explicit owner action: Set Up and Try Again, the start plan, update, remove services, the command line tool link (`add-app-distribution`), registering a local model server, and adding, listing and removing agent client tokens and issuing one token for another client. The app still never opens the private sockets, never runs another installation's `macus` or `incus`, never writes another program's configuration, and shows a token secret only in the one-time Issue Token sheet.

## Risks

- **A token file on disk.** Any process of the owner can read `STATE/clients/*.token`, as with any agent's own credential file. Mitigation: owner-only files, the `delegation` profile only, 90-day expiry, revocation from the CLI and the Access Log, and ExOS approval for anything that creates or writes.
- **A detached child.** If setup hangs, nothing the app does stops it. Mitigation: `start`'s own bounded operation and interruption rules apply unchanged; the app offers Copy Diagnostics and names `macus runtime status`.
- **Agent CLIs change.** `claude mcp add` and `codex mcp add` syntax may change. Mitigation: task 3.2 checks the printed commands against pinned versions, and the bridge command alone always works.
- **Estimates.** Typical durations vary by Mac and network. Mitigation: measured download speed, an "about" label, and weights tuned from acceptance records.

## Migration

None. New flags and commands are additive; `start` without `--progress json` behaves as today.

## Open Questions

- Whether the app should post a macOS notification when setup finishes while its window is closed.
- Whether `macus mcp client add` should know other agents' commands (for example editors with MCP settings) or leave them to the bridge command.
