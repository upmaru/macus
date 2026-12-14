# Spec Delta

## ADDED Requirements

### Requirement: Machine-readable progress

`macus start` SHALL accept `--progress json`, writing one JSON object per progress event with the operation ID, stage, state, elapsed seconds and, when known, completed and total bytes, detail, error code and expected reboot, and `--progress-file PATH`, writing those lines to a file instead of stderr. The file SHALL be created owner-only, replaced at each start inside the bootstrap lock, begin with a header line carrying a unique `run_id`, process ID, start time and build, and end with a result line of `ready`, `failed` or `interrupted` whenever `start` exits through a path it handles.

For the canonical setup file the writer SHALL hold the bootstrap lock through its final write. Before replacement it SHALL preserve the previous file by atomic rename to the owner-only `STATE/setup/pending/<run_id>.jsonl`. If preservation fails it SHALL leave the previous file intact and refuse replacement.

#### Scenario: Retry before the server collected history

- **WHEN** Try Again begins before the previous run has been imported
- **THEN** the old run remains available for import under its original ID and the new file has a different ID.

#### Scenario: Progress to a file

- **WHEN** `macus start --progress json --progress-file STATE/setup/progress.jsonl` runs to a ready runtime
- **THEN** the file holds the header, one line per event, and `{"result":"ready",…}` last, and stderr carries no progress.

#### Scenario: Interrupted with Control-C

- **WHEN** the owner interrupts that `start`
- **THEN** the last line is a result of `interrupted` and the state is handled as `start` already handles an interruption.

### Requirement: Start plan

`macus start --plan [--json]` SHALL report, without taking the bootstrap lock or writing anything, whether an appliance must be downloaded and its size, whether one is cached, the default configuration's CPUs, memory and disk, the state directory and the stages `start` would run, and SHALL fail only on preflight errors.

#### Scenario: Fresh state

- **WHEN** the owner runs `macus start --plan --json` for an empty state directory
- **THEN** it reports the download size, the default resources and the stages, and the state directory is still empty.
