# Proposal

## Why

Before it activates a service, `macus start` reads every property list in the user's LaunchAgents folder to find legacy or foreign jobs that target the same state. It reads each one with the check meant for Macus's own files, which requires a regular file owned by the user. Any other application that installs a root-owned or symlinked property list there stops start with `invalid_configuration: Expected an owned regular file`, although the file has nothing to do with Macus. A malformed property list stops it too. Upgrade and rollback run the same scan.

## What Changes

- A property list in the shared LaunchAgents folder that is owned by another user or is a symlink is read and judged by its content. An unrelated one is ignored.
- One that targets the selected state is always a conflict, including one with a Macus label, because Macus never registers a service that way.
- A file that cannot be read or parsed no longer stops start, except when its name belongs to Macus or a legacy service, or when its readable bytes name the selected state. Those are conflicts. Any other is skipped with one warning on stderr that names it, so the gap in the check is visible.
- Macus's own property list destinations, the state's `launchd` directory and `macus services remove` and `inspect` keep the strict ownership check.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `service-delivery`: how the conflict scan treats property lists that Macus does not own.

## Impact

`Sources/Macus/Bootstrap/StartupCoordinator.swift` (the scan), `Sources/Macus/Bootstrap/LaunchAgent.swift` (the second reader), `docs/cli.md` and the startup tests. No launchd job, property list, API or state format changes. Hardware acceptance is not required.

`--progress none` hides the warning, as it does every start diagnostic. Conflicts are reported in every mode.
