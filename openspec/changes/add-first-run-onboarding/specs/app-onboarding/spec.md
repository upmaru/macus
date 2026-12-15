# Spec Delta

## ADDED Requirements

### Requirement: First-run flow

The shared desktop SHALL complete local setup and pairing without central sign-in or host registration. It MUST NOT invoke an incompatible bundled helper.

`Macus.app` SHALL show a first-run flow of Welcome, Set up, Connect and Ready when its installation detection finds no installation for the default state, and SHALL show only Connect and Ready when another installation serves that state. The app SHALL NOT register services, create state or start anything before the owner clicks Set Up. Welcome SHALL show the download size, resources and state directory from `macus start --plan --json`.

#### Scenario: Unsupported helper contract

- **WHEN** the selected bundle cannot interpret the helper contract
- **THEN** the client reports incompatibility without running setup or selecting a different installation

#### Scenario: Fresh Mac

- **WHEN** the owner opens `Macus.app` from Applications on a Mac with no Macus state
- **THEN** the app shows Welcome with the appliance size, CPUs, memory, disk and state directory reported by the plan
- **AND** no job is registered and no file is written in the state directory until Set Up is clicked.

#### Scenario: Homebrew installation

- **WHEN** the default state is served by the Homebrew formula's `macus`
- **THEN** the app skips Welcome and Set up and opens Connect.

### Requirement: Setup progress

During setup the app SHALL show an overall progress bar with an approximate time left, and every stage `macus start` will run with a plain explanation of what it does and its state: pending, active with elapsed time, complete with duration, skipped or failed. The download SHALL show bytes, speed and time left, and first boot SHALL show the guest phase. The app SHALL take all of this from `macus start`'s machine-readable progress.

#### Scenario: Download in progress

- **WHEN** `macus start` reports acquisition active with 180 MB of 412 MB done
- **THEN** the download step shows its own bar with 180 MB of 412 MB, the speed and the time left, the overall bar advances, and later steps show their explanations as pending.

#### Scenario: Cached appliance

- **WHEN** the appliance is already cached and `start` reports acquisition skipped
- **THEN** the step shows "Already done" and the overall bar counts it as finished.

### Requirement: Setup outlives the app

The app SHALL run its bundled `macus start` detached from its own process, with progress written to `STATE/setup/progress.jsonl`, so that quitting or crashing the app neither stops setup nor loses its progress. On launch the app SHALL resume showing a running setup, its result, or an interrupted run, from that file alone, and SHALL NOT open `runtime.sock` or `incus.sock`.

#### Scenario: Quit during the download

- **WHEN** the owner quits the app while the appliance downloads, then opens it a minute later
- **THEN** the download has continued and the app shows the current step and progress.

#### Scenario: Interrupted run

- **WHEN** the Mac lost power during setup, so the progress file has no result line and its process is gone
- **THEN** the app shows the setup as interrupted at the last active stage and offers Try Again.

### Requirement: Failure and retry

When a stage fails, the app SHALL show which stage failed and the runtime's last error, SHALL state that the download, disk and Incus data were kept, and SHALL offer Try Again and Copy Diagnostics. Try Again SHALL run the same `macus start` again. Copy Diagnostics SHALL copy `macus runtime status --json` and the end of the start log only when clicked and SHALL send nothing anywhere.

#### Scenario: First boot fails

- **WHEN** provisioning fails because the guest did not report ready
- **THEN** First boot shows the error expanded, finished steps collapse, and nothing in the state directory is deleted.

#### Scenario: Try again

- **WHEN** the owner clicks Try Again after that failure
- **THEN** the earlier stages report skipped and setup resumes at first boot.

### Requirement: Connect step

The Connect step SHALL require the app's own enrollment before Continue, SHALL offer the command line tool link, and SHALL offer to register an optional model server through the bundled `macus models add --check`, which saves nothing when the check fails.

#### Scenario: Continue needs the app connected

- **WHEN** the owner has not connected the app
- **THEN** Continue is disabled.

#### Scenario: Model server not reachable

- **WHEN** the owner enters `local-spark` at `http://spark.local:8000/v1` and the server does not answer
- **THEN** the app shows the check's error and no provider is registered.

### Requirement: Ready step

The Ready step SHALL offer Claude Code, Codex and another MCP client. For an agent, it SHALL show the command that adds Macus through `macus mcp` with that agent's token file and the `macus skill install` command, and Copy SHALL issue the agent's client token first if it has none. The app SHALL NOT write any other program's configuration and SHALL NOT put a token secret on the clipboard. For another client it SHALL show the endpoint, a token issued only on request and shown once, and the certificate path.

#### Scenario: Connect Claude Code

- **WHEN** the owner clicks Copy on the Claude Code tab for the first time
- **THEN** the bundled `macus mcp client add claude` creates `STATE/clients/claude.token`, and the clipboard holds `claude mcp add macus -- macus mcp --token-file <path>`, without the secret.

#### Scenario: Other programs untouched

- **WHEN** the owner completes Ready for Claude Code and Codex
- **THEN** nothing under `~/.claude` or `~/.codex` was written by the app.
