# Setup plan and progress examples

Examples of [the plan and the progress file](../../../docs/setup-progress.md) for the tests of a program that reads them, such as Macus.app. They are synthetic: the paths, IDs, times and sizes belong to no real Mac, and the process ID is only a number.

| File | Case |
| --- | --- |
| `plan-fresh.json` | Nothing is set up yet. The appliance must be downloaded |
| `plan-cached.json` | The appliance is already downloaded |
| `plan-existing.json` | The state has a runtime, and `--without-client` was used |
| `progress-running.jsonl` | A download that is still going. There is no result line |
| `progress-ready.jsonl` | A complete first setup |
| `progress-cached.jsonl` | A complete setup with an appliance that was already downloaded |
| `progress-failed.jsonl` | First boot failed |
| `progress-interrupted.jsonl` | Stopped with Ctrl-C during first boot |

`progress-running.jsonl` is also what a run leaves behind that ended without a result, for example after a power loss. The difference is only whether the process in the header still runs, so set that up in your test.

`SetupProgressTests` checks that Macus writes exactly these files. After a deliberate change of the format, write them again:

```sh
MACUS_WRITE_SETUP_FIXTURES=1 swift test --filter setupFixturesMatchTheWriter
```
