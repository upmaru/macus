# Spec Delta

## ADDED Requirements

### Requirement: Machine-readable progress

`macus start` SHALL accept `--progress json`, writing one JSON object per progress event with the operation ID, stage, state, elapsed seconds and, when known, completed and total bytes, detail, error code and expected reboot, and with it `--progress-file PATH`, writing those lines to a file instead of stderr. Events that differ only in elapsed time SHALL NOT be written, and events that differ only in bytes SHALL be written at most once a second. An appliance taken from the cache SHALL complete acquisition with the detail `cached`. Without these options `macus start` SHALL behave as before.

The file SHALL be created owner-only, begin with a header line carrying a unique `run_id`, process ID, that process's start time and build, and end with a result line of `ready`, `failed` or `interrupted` whenever `start` exits through a path it handles after the file was created. The writer SHALL hold the bootstrap lock from before the header through its final write, and SHALL NOT touch the file of a run that holds the lock. The file SHALL contain no credential and no output of another program.

The canonical file is `STATE/setup/progress.jsonl`. Before replacing it the writer SHALL preserve the previous file by atomic rename to the owner-only `STATE/setup/pending/<run_id>.jsonl`, or, when it has no readable header, under a new name in `STATE/setup/unreadable/`, never replacing a file there. If preservation fails it SHALL leave the previous file intact and refuse to start. Any other `PATH` SHALL be refused when it exists.

#### Scenario: Retry before the server collected history

- **WHEN** Try Again begins before the previous run has been imported
- **THEN** the old run remains available for import under its original ID and the new file has a different ID.

#### Scenario: Progress to a file

- **WHEN** `macus start --progress json --progress-file STATE/setup/progress.jsonl` runs to a ready runtime
- **THEN** the file holds the header, the event lines, and `{"result":"ready",…}` last, and stderr carries no progress.

#### Scenario: Interrupted with Control-C

- **WHEN** the owner interrupts that `start`
- **THEN** the last line is a result of `interrupted` and the state is handled as `start` already handles an interruption.

#### Scenario: Host check fails

- **WHEN** that `start` runs on a Mac that cannot run the appliance
- **THEN** the file ends with a result of `failed` and the reason, and nothing was downloaded.

#### Scenario: Second start

- **WHEN** a second `start` with the same file runs while the first still holds the bootstrap lock
- **THEN** the second fails with `conflict` and the first run's file is unchanged.

#### Scenario: Long download

- **WHEN** the appliance download reports thousands of received blocks
- **THEN** the file gains at most one line a second for them, and its last byte count before completion is not lost.

### Requirement: Start plan

`macus start --plan [--json]` SHALL report, without taking the bootstrap lock, contacting a Macus service or writing anything, whether an appliance must be downloaded and its size, whether one is cached, the CPUs, memory and disk, the state directory and the stages `start` would run or skip. It SHALL fail only when the state path, the host, the executable's entitlement, the Incus client `start` needs or the runtime's disks would make `start` fail. For a state with a runtime it SHALL report that runtime's own resources and no download.

#### Scenario: Fresh state

- **WHEN** the owner runs `macus start --plan --json` for an empty state directory
- **THEN** it reports the download size, the default resources and the stages, and the state directory is still empty.

#### Scenario: Missing state directory

- **WHEN** the state directory does not exist
- **THEN** the plan is the same as for an empty one and the directory is not created.

#### Scenario: Cached appliance

- **WHEN** the unpacked appliance is in the cache with the expected size and no runtime exists
- **THEN** the plan reports it as cached with nothing to download.

#### Scenario: Unsupported Mac

- **WHEN** the plan runs on a Mac that cannot run the appliance
- **THEN** it fails with the error `start` would give, and changes nothing.
