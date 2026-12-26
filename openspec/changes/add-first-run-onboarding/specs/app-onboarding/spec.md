# Spec Delta

## ADDED Requirements

### Requirement: First-run flow

`Macus.app` SHALL show a first-run flow of Welcome, Set up, Connect and Ready when the default state has no published endpoint. While the state's progress file holds a run that is still going, failed or was interrupted, the app SHALL show Set up with that run even when an endpoint is published, unless the app has enrolled and the gateway reports the runtime ready. For a failed or interrupted run with a published endpoint it SHALL also offer to continue to Connect. The app SHALL skip Set up when installation detection finds that another installation serves that state. The app SHALL decide which of these to show without running a helper, and whether to show Welcome from the state directory's files alone. It SHALL NOT run a helper before the owner clicks Get Started, and SHALL NOT register services, create state or start anything before the owner clicks Set Up. Set up SHALL show the download size, resources and state directory from `macus start --plan --json` before that click.

The flow SHALL complete local setup and pairing without central sign-in, host registration, a model server or a delegated agent. It MUST NOT invoke an incompatible bundled helper.

#### Scenario: Unsupported helper contract

- **WHEN** the selected bundle cannot interpret the helper contract
- **THEN** the client reports incompatibility without running setup or selecting a different installation

#### Scenario: Fresh Mac

- **WHEN** the owner opens `Macus.app` from Applications on a Mac with no Macus state
- **THEN** the app shows Welcome and has run no helper
- **AND** after Get Started it shows the appliance size, CPUs, memory, disk and state directory reported by the plan
- **AND** no job is registered and no file is written in the state directory until Set Up is clicked.

#### Scenario: Reopened during first boot

- **WHEN** the owner reopens the app after the server published its endpoint and while the runtime is still booting
- **THEN** the app shows Set up at First boot with its progress.

#### Scenario: First boot failed after the endpoint was published

- **WHEN** the progress file ends with a result of `failed` and the endpoint is published
- **THEN** the app shows Set up with the failure and Try Again, and offers to continue to Connect.

#### Scenario: Homebrew installation

- **WHEN** installation detection finds that the default state is registered to the Homebrew formula's `macus`
- **THEN** the app skips Set up and opens Connect.

### Requirement: Bundled helper only on an owner action

The app SHALL run only the `macus` executable inside its own bundle, and only after an explicit owner action that needs it. In the first version these are: checking for an installation and showing the plan, setting up and trying again, copying diagnostics, issuing or revoking the app's own enrollment token, and adding, listing, removing or issuing an agent's token. Opening or relaunching the app and following a running setup SHALL run nothing. The app MUST NOT run another installation's `macus` or `incus`.

#### Scenario: Relaunch during setup

- **WHEN** the owner reopens the app while setup is still running
- **THEN** the app follows the progress file and starts no process.

#### Scenario: Another macus on the PATH

- **WHEN** a Homebrew `macus` is first on the PATH and the owner clicks Set Up
- **THEN** the app runs the `macus` inside its own bundle.

### Requirement: Setup progress

During setup the app SHALL show an overall progress bar with an approximate time left, and every stage `macus start` will run with a plain explanation of what it does and its state: pending, active with elapsed time, complete with duration, skipped or failed. The download SHALL show bytes, speed and time left, and first boot SHALL show the guest phase. The app SHALL take all of this from `macus start`'s machine-readable progress.

#### Scenario: Download in progress

- **WHEN** `macus start` reports acquisition active with 180 MB of 412 MB done
- **THEN** the download step shows its own bar with 180 MB of 412 MB, the speed and the time left, the overall bar advances, and later steps show their explanations as pending.

#### Scenario: Cached appliance

- **WHEN** the appliance is already cached and `start` reports acquisition complete with the detail `cached`
- **THEN** the step shows "Already done" and the overall bar counts it as finished.

### Requirement: Setup outlives the app

The app SHALL run its bundled `macus start --without-client` detached from its own process, whatever is on the PATH, after showing the plan for the same option, with progress written to `STATE/setup/progress.jsonl`, so that quitting or crashing the app neither stops setup nor loses its progress. On launch the app SHALL resume showing a running setup, its result, or an interrupted run, from that file and the process named in its header, and SHALL NOT open `runtime.sock` or `incus.sock`.

#### Scenario: Quit during the download

- **WHEN** the owner quits the app while the appliance downloads, then opens it a minute later
- **THEN** the download has continued and the app shows the current step and progress.

#### Scenario: Incus client on the PATH

- **WHEN** an `incus` executable is on the PATH and the owner clicks Set Up
- **THEN** the plan and the start have the same arguments as without one, `client_setup` is skipped, and no Incus remote is added.

#### Scenario: Interrupted run

- **WHEN** the Mac lost power during setup, so the progress file has no result line and its process is gone
- **THEN** the app shows the setup as interrupted at the last active stage and offers Try Again.

#### Scenario: Reused process ID

- **WHEN** the progress file has no result line and its process ID now belongs to a process that started at another time
- **THEN** the app shows the setup as interrupted.

### Requirement: Failure and retry

When a stage fails, the app SHALL show which stage failed and the last error, SHALL state that the disk and Incus data were kept and whether a finished download was kept, and SHALL offer Try Again and Copy Diagnostics. Try Again SHALL run the same `macus start` again. Copy Diagnostics SHALL copy `macus runtime status --json` and the end of the start log only when clicked and SHALL send nothing anywhere.

#### Scenario: First boot fails

- **WHEN** provisioning fails because the guest did not report ready
- **THEN** First boot shows the error expanded, finished steps collapse, and nothing in the state directory is deleted.

#### Scenario: Download fails

- **WHEN** the connection is lost during the download
- **THEN** the app says that the download starts from the beginning on Try Again.

#### Scenario: Try again

- **WHEN** the owner clicks Try Again after first boot failed
- **THEN** the earlier stages report skipped and setup resumes at first boot.

### Requirement: Connect step

The Connect step SHALL require the app's own enrollment before Continue and SHALL offer the command line tool link. Without that link, or when another `macus` is first on the PATH, the commands on Ready SHALL name the bundled executable's full path.

#### Scenario: Continue needs the app connected

- **WHEN** the owner has not connected the app
- **THEN** Continue is disabled.

#### Scenario: No command line tool

- **WHEN** the owner skips the command line tool
- **THEN** the command for Claude Code names the full path of the `macus` inside the app.

### Requirement: Ready step

The Ready step SHALL offer Claude Code, Codex and another MCP client. For an agent, it SHALL show the command that adds Macus through `macus mcp` with that agent's token file, and a switch that allows that agent to make changes. The switch SHALL be off by default, SHALL show the access of the agent's current token, and SHALL say what the agent can then do and that Macus does not ask before each step. Copy SHALL issue the agent's client token with the access shown if it has none, and changing the switch of an agent that has a token SHALL issue a new one with the access chosen. The app SHALL NOT write any other program's configuration and SHALL NOT put a token secret on the clipboard. For another client it SHALL show the bridge command, the endpoint, a token issued only on request, look only unless the owner turns on the same switch, and shown once, and the certificate path.

#### Scenario: Connect Claude Code

- **WHEN** the owner clicks Copy on the Claude Code tab for the first time
- **THEN** the bundled `macus mcp client add claude` creates `STATE/clients/claude.token`, and the clipboard holds `claude mcp add --scope user macus -- macus mcp --token-file <path>`, without the secret.

#### Scenario: Allow changes

- **WHEN** the owner turns on the switch for Claude Code after copying its command
- **THEN** the bundled `macus mcp client add claude --allow-changes` replaces the token in the same file, the command stays the same, and the switch for Codex stays off.

#### Scenario: Other programs untouched

- **WHEN** the owner completes Ready for Claude Code and Codex
- **THEN** nothing under `~/.claude` or `~/.codex` was written by the app.
