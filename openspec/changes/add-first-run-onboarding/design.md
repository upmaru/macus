# Design

## Context

`add-app-distribution` puts the runtime inside `Macus.app` and lets the app run its bundled `macus` for explicit owner actions (its decision 4). The app process itself never uses Virtualization.framework, never opens `runtime.sock` or `incus.sock`, and reads the runtime through the gateway (`add-native-app`). It already reads owner-local files in the state directory, such as `server/endpoint.json` and the access log.

`macus start` checks the host first, then creates the state directory, takes the bootstrap lock and runs its stages in the client process: acquisition (the download), verification, preparation and service activation run in `macus start` itself; runtime creation, provisioning and readiness are reported from the runtime through `GET /runtime/progress` once the server is up (`StartupCoordinator`). Its progress reaches stderr as text (`--progress auto|plain|none`).

An MCP client reaches Macus today with the endpoint, a bearer token from `macus server token issue` and the gateway certificate trusted as an authority (`docs/mcp.md`).

```
Macus.app                                   macus (bundled)                    runtime
  Welcome      reads the state directory only
  Get Started ── macus services inspect --json, start --plan --json ─▶ change nothing
  Set Up  ── macus start --without-client
             --progress json
             --progress-file STATE/setup/progress.jsonl ─▶ stages ────────────▶ create, boot
  Setting up ◀── tails progress.jsonl ◀──── events, result line   (detached)
  Connect  ── enrollment (add-native-app), CLI link
  Ready    ── macus mcp client add claude ─▶ STATE/clients/claude.token
             shows: claude mcp add --scope user macus -- macus mcp --token-file …

Claude Code ── stdio ──▶ macus mcp ── pinned TLS + bearer ──▶ gateway /mcp
```

## Goals

- From opening the app to a connected agent without a terminal, except pasting one command into the agent's own CLI.
- Setup progress the owner understands: what each stage does, how far along it is, roughly how long is left.
- Quitting the app, sleeping or a failed stage never loses setup state or data.
- No new authority for the app beyond named owner actions through its bundled `macus`.

## Non-Goals

- Delegated agents, model servers and exOS approvals (decision 11).
- Writing another program's configuration (`~/.claude`, `~/.codex`, editor settings). The app shows commands; the owner runs them.
- A GUI for everything `macus` does.
- Onboarding for a Homebrew installation. Its owner runs `macus start`; the app, if installed, is a client and skips to Connect.

## Decisions

### Client and product responsibilities

The shared Rust and GPUI Kit workspace in `upmaru/opsmaru-desktop` owns Welcome, Set up, Connect and Ready, under its own OpenSpec change. Its Macus adapter checks the supported helper contract before dispatching a named owner action. Unknown versions fail with a compatibility diagnostic before any mutation. Macus supplies the commands and recorded plan and progress examples, and verifies recovery using the pinned client. On relaunch the client resumes observing the original setup without starting another one.

Label the local machine and state directory on review. Connect enrolls the app for local workload access and Ready guides agent pairing. Keep optional central sign-in and host registration outside this flow. A central session or outage cannot change which local installation receives an action.

### 1. When onboarding appears

The app decides from files alone what to show, so opening it runs no helper. It checks in this order:

1. **The progress file's run is still going, failed or was interrupted:** Set up, showing that run, whether or not an endpoint is published. A published endpoint does not mean that setup finished: `start` activates the server before it creates and boots the runtime, and leaves it running when a later stage fails.
2. **The default state has a published endpoint:** no onboarding. If the app has not enrolled, Overview offers Connect as today.
3. **Neither:** Welcome.

A failed run stays in the file when the owner later finishes setup in a terminal, because a `start` without `--progress-file` does not write there. So in the first case, a failed or interrupted run with a published endpoint also offers **Continue to Connect**, and an app that has already enrolled goes to Overview when the gateway reports the runtime ready.

**Get Started** on Welcome is the first owner action. It runs `add-app-distribution`'s installation detection (`macus services inspect`) and, when nothing is registered, the plan (decision 2). When another installation (Homebrew or another copy) serves the default state, the flow goes to Connect, because setup belongs to that installation.

The flow can be reopened from the Help menu ("Connect an Agent…"), which opens Ready.

*Changed from the first draft:* Welcome itself ran the plan and the detection. The rule that each run of `macus` needs an owner action (decision 10) excludes that, so both follow Get Started, and the figures appear on Set up before the Set Up button is used.

### 2. The plan

`macus start --plan [--json]` reports what `start` would do for a state without doing any of it: whether an appliance must be downloaded and its size, whether one is cached, the CPUs, memory and disk, the state directory, and the stages it would run. Set up shows these figures, so the app hardcodes none of them.

- **It changes nothing.** It takes no lock, writes no file, contacts no Macus service and runs no `incus` command.
- **The app always asks for it with `--without-client`,** the option that its start uses (decision 3), so the plan shows what Set Up will do.
- **It fails only where `start`'s host check would:** an unusable state path, an unsupported Mac, a missing entitlement, a missing Incus client with no Homebrew (unless `--without-client`), or incomplete runtime disks. The app shows the error before Set Up.
- **Cached** means that the unpacked appliance is there with the size in the catalog. Checking its SHA-256 means reading several gigabytes, so `start` does that, and downloads again if it does not match.
- **For a state that already has a runtime**, the resources are that runtime's own, nothing is downloaded, and the stages that `start` skips are marked.
- **Not checked:** conflicting launchd jobs, a mismatched server release and an Incus remote name that is already taken. `start` checks these before it downloads anything.

### 3. Setup outlives the app

- `macus start --progress json` writes one JSON object per line instead of text: `operation_id`, `stage`, `state`, `elapsed_seconds` since the run started, and when known `completed_bytes`, `total_bytes`, `detail`, `error_code` and `expected_reboot`, the fields of `StartupProgressEvent`. `--progress-file PATH` needs `--progress json` and writes those lines to a file instead of stderr.
- **How often.** A line is written when anything but the time or the byte count changes, and at most once a second for bytes alone. A download reports every received block, and writing each would give a file of many megabytes. With this limit the longest allowed run stays below 1 MiB, the size the server accepts.
- **Header and result.** The file starts with a header line, `{"setup":1,"run_id":"…","pid":…,"started_at":"…","build":{…}}`, and ends with a result line, `{"result":"ready"|"failed"|"interrupted","exit":n,"finished_at":"…"}` with `error_code` and `message` when it is not `ready`, whenever `start` exits in a way it can handle. `started_at` is the start time of the writing process as the kernel reports it, in whole seconds, so a reader can compare it and the `pid` with the running process. `run_id` is a fresh UUID for each run.
- **Lock.** The writer holds the bootstrap lock from before the header until after the result line. Without the new option `start` runs its host check before it creates the state directory and takes the lock, and releases the lock before Docker setup. With `--progress-file` it creates the state directory and takes the lock first and keeps it to the end, so a failed host check and a Docker failure also reach the file. When another `start` holds the lock, this one fails with `conflict` and leaves that run's file alone.
- **No file at all.** Some failures come before a file can be written: a wrong option, a state path that `start` refuses, a held lock, or a file that cannot be created. These are reported only on stderr and in the exit status.
- **Files.** `STATE/setup/` is `0700` and the file is `0600`. The canonical path is `STATE/setup/progress.jsonl`. Before replacing it, under the lock, the writer moves the previous file atomically to `STATE/setup/pending/<run_id>.jsonl` for `add-server-store`, never over an existing file. If that fails, it leaves the file intact and refuses to start. A previous file without a readable header cannot be imported and has no ID, so it is kept as `STATE/setup/unreadable/<new UUID>.jsonl` instead of blocking every later setup. Any other `PATH` must not exist yet, so the option never overwrites a file.
- **A write that fails later**, for example on a full disk, does not stop setup. `start` says so once on stderr and stops writing progress.
- **No secrets.** The file has stage names, counts, phases and the error messages that `start` prints. It never has the output of a program that `start` runs, a token or a key. Warnings go to stderr as text.
- **Detached run.** After the owner clicks Set Up, the app creates `STATE/setup/` and starts its bundled `macus start --without-client --progress json --progress-file STATE/setup/progress.jsonl` in a new session (`POSIX_SPAWN_SETSID`), with stdin from `/dev/null` and stdout and stderr appended to `STATE/setup/start.log`. Quitting the app, or the app crashing, sends it no signal and breaks no pipe it writes to.
- **Always `--without-client`,** whether or not an `incus` command is on the PATH, for setup and Try Again. The restart after an update does the same. Setting up the `incus` command is a separate step that the owner takes with `macus client setup`. `add-app-distribution`, decision 5, has the reasons and what the option means for an existing Incus or Docker setup.
- **Following it.** The app tails the file, as it tails the access log. On launch it reads the file: a result line shows the result; no result line and a live process matching the header's `pid` and `started_at` means setup is still running and the app follows it; no result line and no such process means the run ended without one (power loss, a kill), shown as interrupted with Try Again.
- The app never opens `runtime.sock`. The later stages already come from the runtime through `macus start`'s own `GET /runtime/progress` polling, so they reach the file like the others.

### 4. What the progress shows

- **Steps:** the stages from the plan, in order. Titles and one-sentence explanations are the app's own words ("Download the exOS appliance: a small NixOS-based system with Incus, ZFS and QEMU…"). `client_setup` is always marked skipped in the app's plan, because the app always passes `--without-client`.
- **State:** pending, active (spinner, elapsed time), complete (duration), skipped ("Already done"), failed. `elapsed_seconds` counts from the start of the run, so a stage's duration is the difference between its first and last lines.
- **A cached appliance.** `start` does not skip acquisition for one. It checks the whole disk again, which takes a while, and then reports `complete` with `detail` `cached`. The app shows "Already done" for that. `skipped` is reported when the runtime already exists.
- **Detail:** the download's bytes, speed and time left from `completed_bytes`/`total_bytes`; the guest phase during first boot from `detail`, with `readableDetail`'s wording.
- **Overall bar:** stages are weighted by typical duration (constants in the app, tuned from hardware acceptance records), with the download weighted by its measured bytes. The time left is labelled "about" and never counts backwards past zero; when a stage overruns, the estimate grows rather than lying.

### 5. Failure and retry

A `failed` event or result shows the failed stage expanded with the last error and what was kept. The disk and any Incus data are always kept, as the project requires. A finished and checked download is kept too. **An unfinished download is not**: `start` removes it and downloads from the beginning next time, and the app says so.

Finished steps collapse to their titles. **Try Again** runs the same command again; `start` is already repeatable, and once the runtime exists it reports the earlier stages as skipped, so the bar resumes where it stopped. **Copy Diagnostics** copies `macus runtime status --json` and the last 200 lines of `start.log`, only when clicked. Nothing is sent anywhere.

### 6. Connect

- **Let this app see your instances** is required: the app's own enrollment from `add-native-app`, decision 6. Continue stays disabled until it succeeds.
- **Command line tool:** `add-app-distribution`'s link action, so agents can find `macus` for the bridge. If the owner skips it, or another `macus` is already on the PATH, the commands on Ready name the bundled executable's full path instead, and in the second case the app says which other one it found.

### 7. The MCP bridge

- `macus mcp --token-file PATH [--state-dir DIR]` speaks MCP over stdio: one JSON-RPC message per line on stdin and stdout. Both paths are absolute, like every path of the CLI.
- For each message it sends `POST /mcp` to the gateway found in `STATE/server/endpoint.json`, with the pinned certificate and TLS 1.3 exactly as the `macus` CLI does, and the bearer token read from the file for that request. A JSON reply becomes one line on stdout and an event-stream reply one line per message.
- **Refusals without an ID.** The gateway refuses some requests before it reads their ID, for example with a 401. The bridge adds the request's ID, because a stdio client finds its request only by that.
- **Notifications and responses.** The gateway accepts no notification and answers one with 400. The bridge writes nothing to stdout for it. It does not forward an agent's JSON-RPC responses, which Streamable HTTP does not allow and which answer nothing, because the gateway asks agents nothing.
- **Cancelling.** Over HTTP a client cancels by closing the request's connection. So the bridge does that when the agent sends `notifications/cancelled`, and does not forward the notification, which the gateway would refuse. The gateway then stops the work, and the request gets no answer.
- **Limits.** Eight requests run at once and 64 more wait. The next one is refused at once with `too_many_requests`: a bridge that stopped reading until there was room could not see a cancellation. A message over 1 MiB is refused with `message_too_large`. In both cases nothing was sent.
- It adds no tools of its own, changes no message and sends none twice. It never logs bodies; stderr carries only connection diagnostics.
- **Its own errors** are JSON-RPC errors whose `data.code` names the condition, with `data.dispatched` as in `execute`. When the gateway is unreachable the code is `macus_unavailable` (-31000). The bridge keeps running and reads `endpoint.json` again for the next request. An expired, revoked or unknown token gives `token_invalid` (-31001) with the command that issues a new one: `macus mcp client add NAME` for a client's own file in `STATE/clients/`, and `macus server token issue` for any other file. The first gives look only, so the message also says that `--allow-changes` allows changes.
- **It never uses a token file** that is not a regular file owned by the user with mode `0600`, so a token that other users could read is never sent. It keeps running then and answers each request with `token_invalid`, the reason and the repair command. Only wrong arguments end it. The first draft ended it for a bad file too, but an agent may remember a server that exits for days (Risks).
- **The version check has its own limit.** `server/discover` gets `macus_unavailable` when the gateway has not answered within 2 seconds. Claude Code waits at most 3 seconds for it, as read from the program. Every other request may take as long as the gateway allows.

**Which agents can connect.** The gateway speaks only MCP `2026-07-28`, which has no `initialize` handshake. The bridge does not translate the older one: it forwards `initialize`, and the gateway refuses it and names the version it supports. So an agent must try the new version first on a stdio server:

| Agent | Over stdio | Expected |
| --- | --- | --- |
| Claude Code from 2.1.292 | Tries the new version first, unless `MCP_PROTOCOL_NEGOTIATION=legacy` is set | Connects |
| Claude Code before 2.1.292 | Not stated in its changelog | May not connect |
| Codex from 0.173.0 | Tries the new version first, because `mcp_connection_sharing` is on by default | Connects |
| Codex before 0.173.0 | Sends `initialize`, because that feature is off by default | **Does not connect** with its default settings |

This was read from Claude Code's changelog and Codex's source on 2026-12-26. Neither agent was run against Macus, which task 3.2 still asks for. An agent that starts while Macus is down falls back to `initialize` too, and has to reconnect once Macus runs. A later outage needs no reconnect.

### 8. Agent client tokens and their scopes

- `macus mcp client add NAME [--allow-changes] [--expires-in DURATION]` issues a token through the same owner-local issuance as `macus server token issue`, with principal `agent:NAME` and a default expiry of 90 days. It writes the secret atomically to `STATE/clients/NAME.token` (`0600`, directory `0700`) and records the client (token ID, scopes, expiry, never the secret) as a governed agent client in the server store. The store has no such record yet, so task 3.2 adds its table, state graph and `/control` routes as `add-server-store` describes them. If the client already had a token, that token is revoked after the new file is in place.
- It prints the command for that agent. Known names: `claude` prints `claude mcp add --scope user macus -- macus mcp --token-file …`; `codex` prints `codex mcp add macus -- macus mcp --token-file …`. Any other name prints the bridge command alone. It also says which access the client now has. `--json` prints the same facts as fields that the app reads (`mcp-bridge` spec).
- **For Claude Code the command has `--scope user`.** Without it, `claude mcp add` adds Macus only for the project folder the owner is in, so the agent would seem not connected in every other folder. Codex always adds a server for all projects.
- **Replacing a token** takes two steps in the server, because `macus` writes the file in between: the server issues the new token with its record, and once the file is in place it revokes the client's other tokens. If the second step fails, `add` ends with an error, both tokens work and `list` shows both. The next `add` or `remove` of that client revokes them. No token of a client is ever valid without a record.
- **Names** have 1 to 63 lowercase letters, digits, `_` or `-` and start with a letter or digit, because a name is also a file name and the Mac's file system ignores case. The principal `agent:NAME` is only for these tokens: `macus server token issue` refuses it.
- `macus mcp client remove NAME` revokes the token, moves the client to `removed` and deletes the token file. `macus mcp client list` shows names, access, scopes and expiry.

#### Owner decision: what a connected agent may do

**Decided on 2026-12-26: option C.** A connected agent may only look, and the owner may allow changes for one agent with a switch. The exact scopes are:

| Access | Scopes |
| --- | --- |
| **Look only** (default) | `runtime.read`, `incus.read` |
| **Changes allowed** | `runtime.read`, `incus.read`, `incus.write`, `incus.exec` |

- **On the command line.** `macus mcp client add NAME` issues look only, and `--allow-changes` allows changes. The option states the access of the token being issued, not a lasting setting: without it the new token is always look only, also for a client that had changes allowed. The output says which access the client now has. So a renewal never keeps the wider access unnoticed.
- **On Ready** the choice is a switch, off by default, with this text: "Allow changes. This agent can create, change and stop your containers and virtual machines and run commands in them. Macus does not ask you before each step." Changing the switch issues a new token to the same file, so the agent needs no new setup, and revokes the old token.
- **Never issued here.** Onboarding and `macus mcp client` issue nothing beyond this table, on first issuance or rotation: no `runtime.write`, `runtime.delete`, `incus.delete` or `incus.native.*` scope. An owner who wants those uses `macus server token issue --scope`.

**Image sources, decided on 2026-12-26.** A fresh Macus approves no image source for agents. The owner makes the first instance, with the `incus` command or, once the desktop has it, from the form that `allow-app-instance-creation` allows. That form approves its source for the one instance only. An agent with changes allowed can then use the image while Macus holds it. Letting agents download images needs its own plan, with a switch that is off at first.

What was considered is kept below. Without exOS nobody approves an agent's steps one by one, so the token's scopes are the only limit. What today's scopes mean, checked in the source:

- `runtime.read` and `incus.read` let an agent see the Linux system, instances, images, networks and storage. They change nothing. Instance settings are included, so a secret that the owner stored in one is visible.
- `incus.write` lets it create, start, stop, change and snapshot instances. A new instance needs an image that Macus already has, because no remote image source is approved by default. A fresh Macus has none, so the owner has to start the first instance. It has no delete operation, but it can still lose data: an instance changed to *ephemeral* is removed when it stops.
- `incus.exec` lets it run any command as root inside any running instance, including deleting files there and using the network from there.
- Both reach every Incus project, including the one that runs Docker's engine, and so any Mac folder the owner has shared with it. A fresh Macus shares no folder. Neither runs anything on the Mac itself.
- `runtime.write` is different. It can replace the Linux system's configuration, which includes the list of shared Mac folders. With it, an agent could stop Linux, share a folder of the Mac with write access and start it again.

| Option | Scopes | Good | Bad |
| --- | --- | --- | --- |
| A. Look only | `runtime.read`, `incus.read` | The agent can break nothing | It can answer questions, but not do any work. Owners who want more must issue a token by hand |
| B. Look and act, always | A plus `incus.write`, `incus.exec` | Useful at once | Every connected agent can run commands in, change and stop every instance, with no approval, and the owner may not have noticed that they agreed |
| **C. Look only, and the owner may allow changes for one agent** | A by default. B's scopes after a separate, explained choice for that agent | Safe by default, useful by choice, and visible later in `macus mcp client list` | One more choice on Ready, and "allow changes" is still all instances or none |

### 9. Ready

Tabs for Claude Code, Codex and Other MCP client.

- **Agent tabs:** "Add Macus to …" with the command from decision 8 and Copy, the switch from decision 8, and a first request to try, such as "List my Macus instances". Copy runs `macus mcp client add` first when that client has no token file, so a token exists only once the owner chose that agent. The secret never reaches the clipboard: the command names the file. When the owner opens Ready, the app reads the access of the current tokens with `macus mcp client list --json`, so the switch shows what is true.
- **Other MCP client:** the same bridge command for clients that can start a program. For clients that speak HTTP directly: the endpoint, **Issue Token…** (bundled `macus server token issue` with the look-only scopes, or those that allow changes after the same switch, shown once in a sheet), and the certificate path with Reveal.
- **Open Macus** ends the flow at Overview.

### 10. The app's authority

`AGENTS.md` and `openspec/config.yaml` state the rule for the first version: the app may run only the `macus` inside its own bundle, and each run needs an explicit owner action. The actions are:

- checking for an installation and showing the start plan (Get Started), and setting up (Set Up, Try Again);
- reading `macus runtime status` for Copy Diagnostics;
- the app's own enrollment token;
- adding, listing and removing agent client tokens, and issuing one token for another client.

Linking the command line tool is an owner action too, but it runs no `macus`. Opening the app, relaunching it and following a running setup run nothing. The app still never opens the private sockets, never runs another installation's `macus` or `incus`, never writes another program's configuration, and shows a token secret only in the one-time Issue Token sheet.

Updates and removing the services stay with `add-app-distribution`, whose task 1.1 adds them to the rule when they are built. The later version adds its own actions. [`allow-app-agent-requests`](../allow-app-agent-requests/design.md#2-what-the-app-may-run) adds the requests and projects of agents.

### 11. Later version

Set aside until exOS delegation and model providers exist. **No task in this change covers it, and approving this change does not approve it.** It needs its own tasks and a fresh review against the source. It starts after `add-model-providers` and `add-agent-provisioning`.

- **Model server step.** Connect gains an optional step for a model server on the Mac or the local network: name, URL, model and how many requests at a time. **Check and Add** runs the bundled `macus models add NAME --kind local --base-url URL --models MODEL --max-concurrency N --check`, which resolves the name under the local-network rule and asks the server for its models before it saves anything. Skip leaves providers for later. The app's authority gains this action.
- **Delegation skill.** Ready shows `macus skill install claude|codex` for the skill in `add-agent-provisioning`.
- **The `delegation` profile.** A further choice of access for an agent that hands work to agents in instances under exOS approval. Its base list is `runtime.read`, `incus.read`, `models.read`, `instance.mounts`, `agents.provision` and `agents.tasks`, as `search` names them, and it has none of the scopes that decision 8 rules out, nor `incus.write` or `incus.exec`. At issuance or rotation it includes `policy.read` and `policy.propose` when `add-policy-drafts` is enabled and, independently, `sites.preview` when `add-network-map` previews are enabled. Changing either setting leaves existing tokens unchanged. `skills.read` and `skills.install` ([Macus #93](https://github.com/upmaru/macus/pull/93)) stay an explicit `macus server token issue --scope`, with matching exOS grants. New instances and writable mounts still need the owner's approval under exOS policy.
- **Acceptance.** `add-agent-provisioning` acceptance 3.3, run from a session that was connected through onboarding.

## Risks

- **An agent that may make changes acts without asking.** Macus has no approval step before exOS. Mitigation: look only by default and again at every renewal, a separate switch for each agent with a plain explanation, no delete, native or runtime-changing scope, 90-day expiry and revocation that takes effect within 5 seconds.
- **A token file on disk.** Any process of the owner can read `STATE/clients/*.token`, as with any agent's own credential file. Mitigation: owner-only files, limited scopes, expiry and revocation.
- **A detached child.** If setup hangs, nothing the app does stops it. Mitigation: `start`'s own time limit and interruption rules apply unchanged; the app offers Copy Diagnostics and names `macus runtime status`.
- **An agent with an older MCP version cannot connect.** Codex before 0.173.0 is one, with its default settings. Mitigation: `docs/mcp.md` names the oldest versions that should connect, and the gateway's refusal names the version it supports.
- **Claude Code may remember a bad start for 7 days.** Its changelog says that a local server that does not answer the version check (2.1.292), or that exits early for any reason (2.1.318), is connected the older way for 7 days, which Macus does not support. So the bridge always starts and always answers the check quickly, with an error if it must (decision 7). That Claude Code does not remember such an error is expected from the program's text, not tested, and no way to clear its memory is confirmed. Mitigation: the run in task 3.2 covers these starts.
- **Agent CLIs change.** `claude mcp add` and `codex mcp add` syntax may change. Mitigation: task 3.2 checks the printed commands against pinned versions, and the bridge command alone always works.
- **Estimates.** Typical durations vary by Mac and network. Mitigation: measured download speed, an "about" label, and weights tuned from acceptance records.

## Migration

None. New flags and commands are additive; `start` without the new options behaves as today.

## Open Questions

- Whether the app should post a macOS notification when setup finishes while its window is closed.
- Whether `macus mcp client add` should know other agents' commands (for example editors with MCP settings) or leave them to the bridge command.
