# Setup plan and progress for programs

This page is for people who write a program that runs `macus start`, such as Macus.app. To use Macus yourself, read [the command reference](cli.md#macus-start).

`macus start` can tell another program what it will do and how far it is:

- `macus start --plan --json` reports the download, the resources and the stages, and changes nothing.
- `macus start --progress json` writes each progress event as one line of JSON.
- `--progress-file PATH` puts those lines in a private file, so the program can close and pick up the progress later.

In this page, `STATE` is the selected state directory. Both formats are version 1. New fields may be added, so ignore fields and lines that you don't know. A change that breaks a reader gets a new version number.

## The plan

```sh
macus start --plan --json
```

```json
{
  "plan": 1,
  "state_directory": "/Users/example/.tama/incus-mac",
  "runtime": "absent",
  "appliance": {
    "id": "example-appliance",
    "cached": false,
    "download_required": true,
    "download_bytes": 1000000000
  },
  "configuration": { "cpu_count": 4, "memory_mib": 4096, "data_disk_gib": 32 },
  "stages": [
    { "stage": "preflight", "skip": false },
    { "stage": "acquisition", "skip": false }
  ]
}
```

| Field | Meaning |
| --- | --- |
| `plan` | The version of this format |
| `runtime` | `absent`, or `existing` when the state already has a runtime |
| `appliance.id` | The appliance that a new runtime uses. Left out for an existing runtime |
| `appliance.cached` | The unpacked appliance is there and has the expected size |
| `appliance.download_required`, `download_bytes` | Whether start downloads the appliance, and the size of the download. The size is `0` when nothing is downloaded |
| `configuration` | The CPUs, memory and data disk of the new runtime, or of the existing one |
| `stages` | All [stages](#stages) in order. `skip` is `true` for a stage that start will not run |

The plan takes no lock, runs no `incus` command, contacts no Macus service and writes nothing. It works while another `macus start` is running.

It fails, with exit status 1 and [the usual error](cli.md#results-and-errors), when start would refuse this Mac or this state: an unusable state directory, no virtualization support, a missing entitlement, no `incus` and no Homebrew (unless you add `--without-client`), or incomplete runtime disks.

Some things are only known when start runs:

- Start checks the SHA-256 of a cached appliance, and downloads it again if it doesn't match. The plan only looks at the size.
- `provisioning` is not marked as skipped for an existing runtime. Start skips it when Linux is already running.
- Start also checks for conflicting background jobs, a mismatched server and an `incus` remote name that is already used. It does that before it downloads anything.

You can combine `--plan` with `--state-dir`, `--json`, `--timeout`, `--without-client`, `--incus`, `--remote` and `--set-default`, but not with the progress or Docker options.

## Progress events

`--progress json` writes one JSON object per line on standard error. The result of `--json` still goes to standard output.

```json
{"completed_bytes":250000000,"elapsed_seconds":21,"operation_id":"…","stage":"acquisition","state":"active","total_bytes":1000000000}
```

| Field | Meaning |
| --- | --- |
| `operation_id` | The same for every event of one start |
| `stage`, `state` | A [stage](#stages), and `pending`, `active`, `complete`, `skipped` or `failed` |
| `elapsed_seconds` | Whole seconds since start began, not since the stage began |
| `completed_bytes`, `total_bytes` | The download, when known |
| `detail` | More about the stage, when known: the guest's phase during `provisioning`, or the error of a failed stage |
| `error_code` | The error code of a failed stage |
| `expected_reboot` | `true` while Linux makes its planned restart |

A line is written when something other than the time or the byte count changes. Byte counts are written at most once a second, and the last one before a change is always written. So a stage that waits writes nothing: count its time yourself.

When the appliance is already there, `acquisition` ends with `complete` and the detail `cached`. A downloaded one ends with the detail `verified`.

Without a progress file, warnings are lines with a `diagnostic` field, such as `{"diagnostic":"Warning: …"}`. A failure ends with the usual error, so the last lines can be plain text unless you add `--json`.

### Stages

| Stage | What happens |
| --- | --- |
| `preflight` | Checks this Mac and the `incus` client |
| `acquisition` | Checks the cached appliance, or downloads and unpacks it |
| `verification` | The appliance matches its published checksums |
| `preparation` | Prepares the first boot |
| `service_activation` | Starts the background services |
| `runtime_creation` | Creates the disks |
| `provisioning` | Starts Linux and sets it up |
| `readiness` | Waits until Incus answers |
| `client_setup` | Connects `incus`. Skipped with `--without-client`, whether or not you have `incus` |

`readiness` becomes active while `provisioning` is still running, so more than one stage can be active.

## The progress file

```sh
macus start --progress json --progress-file "$HOME/.tama/incus-mac/setup/progress.jsonl"
```

`--progress-file` needs `--progress json` and an absolute path. The file has a header line, the events, and a result line. Standard error then has only warnings and the final error, as text.

```json
{"build":{"revision":"…","version":"0.1.0"},"pid":4242,"run_id":"…","setup":1,"started_at":"2026-01-01T09:00:00Z"}
{"elapsed_seconds":0,"operation_id":"…","stage":"preflight","state":"active"}
{"exit":0,"finished_at":"2026-01-01T09:04:10Z","result":"ready"}
```

| Header field | Meaning |
| --- | --- |
| `setup` | The version of this format |
| `run_id` | A new UUID for each run |
| `pid`, `started_at` | The process that writes the file, and when that process started, in UTC and whole seconds |
| `build` | The `version` and source `revision` of this `macus`, when it records them |

| Result field | Meaning |
| --- | --- |
| `result` | `ready`, `failed` or `interrupted` |
| `exit` | The exit status: `0`, `1` or `130` |
| `finished_at` | When the run ended |
| `error_code`, `message` | Why the run was not ready. The code is `interrupted` after Ctrl-C |

A failure after the last stage, such as in Docker setup, has a `failed` result without a failed stage.

### Follow a run

1. **There is a result line.** The run ended with that result.
2. **There is no result line and the process is still running.** Follow the file. Compare both `pid` and `started_at` with the running process, because macOS reuses process IDs. The start time is the one the kernel reports (`pbi_start_tvsec` of `proc_pidinfo`, or `ps -o lstart=`).
3. **There is no result line and no such process.** The run ended without one, for example because the Mac lost power. Treat it as interrupted. You can run the same command again.

The last line can be incomplete while it is being written. Wait for the line break before you read it.

If the file can't be written any longer, for example because the disk is full, setup continues. `macus` says so once on standard error and writes no result line.

### Where the file goes

Use `STATE/setup/progress.jsonl`. The folder has mode `0700` and the file `0600`. Before a new run replaces this file, the earlier one is moved, never overwritten:

- to `STATE/setup/pending/<run_id>.jsonl`, where the server can collect it
- to `STATE/setup/unreadable/<new UUID>.jsonl` if it has no readable header

If the earlier file can't be kept, start stops before it does anything else. The same happens when the path is a symbolic link or belongs to another user.

You can also name any other path in an existing folder. The file must not exist yet.

### One run at a time

With a progress file, start takes the state's lock before it writes the header and keeps it until after the result. A second `macus start` fails with `conflict` and leaves the file of the first one alone.

Some failures come before there is a file: a wrong option, an unusable state directory, a held lock, or a file that can't be created. Read the exit status and standard error for those.

### What the file never contains

The file has no passwords, tokens or keys. Error messages leave out the output of other programs that start runs, such as `incus`, `brew`, `docker` and `launchctl`. That output is only on standard error. The file can contain paths on your Mac.

## Examples

[`Integration/fixtures/setup`](../Integration/fixtures/setup/README.md) has a plan and a progress file for each case, for the tests of a reader.
