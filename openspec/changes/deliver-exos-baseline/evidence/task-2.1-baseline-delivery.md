# Tasks 1.3, 2.1 and 2.2 — The seed's targets, the helper and the private route

The checks use fixtures: the guest helper as a program on a Mac, sockets in place of vsock, and a fake VM. No installation, VM, appliance or running exOS is involved. **Nothing in the server sends a baseline yet, and what agents may do is unchanged.**

| Contract of exOS | Source |
| --- | --- |
| Directory, owner, mode and limit of the file | [`delivery.ex`](https://github.com/upmaru/exos/blob/6cee675d91adbf1120f44fd5c574fa36fde3e0e1/lib/exos/policy/delivery.ex) and [`exos.nix`](https://github.com/upmaru/exos/blob/6cee675d91adbf1120f44fd5c574fa36fde3e0e1/nix/modules/exos.nix) |
| The report | [design of `deliver-deployment-policy`](https://github.com/upmaru/exos/blob/6cee675d91adbf1120f44fd5c574fa36fde3e0e1/openspec/changes/deliver-deployment-policy/design.md#4-the-report). Its six report fixtures are copied byte for byte to `server/test/fixtures` |
| Targets of the seed | [`seed.ex`](https://github.com/upmaru/exos/blob/6cee675d91adbf1120f44fd5c574fa36fde3e0e1/lib/exos/gateway/seed.ex) |

## Task 1.3

The server already listed the host ID beside the target, so only the check in the helper is new. exOS itself takes a seed without the host.

| Check | Coverage |
| --- | --- |
| [`seed_test.exs`](../../../../server/test/macus/exos/seed_test.exs) | Equal IDs give one target, and different ones give two. The helper takes both seeds as the server writes them. |
| [`test_exos_bridge.py`](../../../../Integration/tests/test_exos_bridge.py), `ExosSeedTests` | A seed that lists only another target is refused, the installed one stays, and nothing of it is in the log. |

## Task 2.1

All in `ExosPolicyTests` of [`test_exos_bridge.py`](../../../../Integration/tests/test_exos_bridge.py).

| Case | Result |
| --- | --- |
| Each `state` | `installed`, `missing` and `unsupported`, for both requests. |
| The report | All six fixtures of exOS are passed on byte for byte. A link, a pipe, broken JSON and more than 64 KiB count as no report. |
| Owner and mode | They are set on the temporary file, before it gets its name. The tests see the calls, because they do not run as root. |
| The same bytes twice | The file is not touched. With another owner, group or mode it is written again, because exOS would refuse it. |
| A stop before each step | The old baseline or the new one is there, whole. The next start removes only the helper's own unfinished files. |
| Limits | 262,144 bytes are taken and one more is refused. So is a body that ends early, and one that is no JSON object. |
| Another peer than the Mac | No answer, and nothing is written. |
| No seed yet | **The baseline is stored,** without a report. Design decision 3 sends it before the seed. |
| An image without the directory | `unsupported`. The directory is not made. |
| exOS | No command is run at any write, so nothing restarts it. |

`sync-guest-payload.py --check` and `check-catalog.py` pass with the new payload.

## Task 2.2

| Case | Test |
| --- | --- |
| Not ready, an upgrade, a rollback and a reset | [`ExosIncusAccessTests.swift`](../../../../Tests/MacusTests/ExosIncusAccessTests.swift) tries both requests at each step of these. All are refused, and none opens a connection. In [`ExosPolicyTests.swift`](../../../../Tests/MacusTests/ExosPolicyTests.swift) a reset begins between the daemon's question and the baseline, which is then not sent. |
| Size, refusals, unchanged bytes | [`ExosRelayTests.swift`](../../../../Tests/MacusTests/ExosRelayTests.swift), through the daemon's socket and the real helper. A refused baseline is not in the error. |
| Older appliances | Without exOS, without the seed port, with a helper that does not know the route, and without the directory. Each is `unsupported`, and no baseline is sent. The helper on `develop` before this change was also asked once by hand: it answers 404. |
| Unclear answers | Twelve, such as another hash, no report field or a hash with `missing`. None counts as stored. A lost answer is an error, and the baseline is sent once. |
| Public health | The same bytes with and without a baseline and its report. |
| The gateway | [`runtime_test.exs`](../../../../server/test/macus_web/runtime_test.exs): 404 for every token under each name. [`client_test.exs`](../../../../server/test/macus/runtime/client_test.exs): the server's own client refuses the route too. |
| MCP | [`dex/runtime_test.exs`](../../../../server/test/macus/dex/runtime_test.exs) runs every runtime operation with all scopes. None asks for the route, and the document does not name it. |

## Repeat with local dependencies

```sh
python3 -m unittest discover -s Integration/tests -p 'test_exos_bridge.py'
python3 Integration/scripts/sync-guest-payload.py --check
python3 Integration/scripts/check-catalog.py
swift test --no-parallel --filter 'Exos|exos|baseline|Baseline|Delivery'
cd server
MIX_ENV=test HEX_OFFLINE=1 mix test --warnings-as-errors test/macus/exos/seed_test.exs \
  test/macus/dex/runtime_test.exs test/macus/runtime/client_test.exs test/macus_web/runtime_test.exs
```

The guards were broken one at a time, 65 changes in all: 43 in the helper, 16 in the daemon and 6 in the server. Each time a test failed, or for one of them did not end. The daemon checks twice that the runtime is ready, so that guard was broken by giving another answer than an error.

## Still open

- **Task B1:** no image has the directory or the settings of exOS for it. Until then every appliance answers `unsupported`.
- **Task 2.3:** the server sends nothing and does not compare the report.
- The real owner and group in the guest, and exOS that reads the file while it runs. Both need an appliance.
