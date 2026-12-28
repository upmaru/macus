# Task 2.16: the seed reaches the running appliance

Recorded on 28 December 2026. **Fixture evidence only.** No appliance, VM, exOS, systemd or installed Macus took part. Socket pairs and Unix sockets stand in for vsock, and a stand-in records the calls to `systemctl`. **No installed Macus delivers a seed**, because no release configures one, and no request changes its path.

| Requirement | Test |
| --- | --- |
| An equal seed changes nothing: same file, no restart, also after the helper restarted | `test_an_equal_seed_changes_nothing` |
| A changed seed replaces the file and restarts exOS exactly once, also when it is sent twice at the same time | `test_a_changed_seed_replaces_the_file_with_one_restart_each`, `test_the_same_change_sent_twice_at_once_restarts_exos_once` |
| A malformed seed, one with a private or unknown field, a repeated field, or a reader key exOS cannot use is refused whole, the installed one stays and nothing of it is logged | `test_a_refused_seed_keeps_the_installed_one_and_is_not_logged` |
| An oversized or incomplete seed installs nothing | `test_an_oversized_or_unfinished_seed_installs_nothing` |
| Only host CID 2 is served | `test_only_the_host_can_send_one` |
| An interrupted write leaves a whole file. A helper killed before the write, the rename, the restart or the last step reports `pending`, and the next delivery finishes the work | `test_an_interrupted_write_keeps_the_installed_seed`, `test_a_helper_killed_at_any_step_leaves_a_whole_seed_and_sends_the_rest_again` |
| A failed restart is reported and tried again | `test_a_failed_restart_is_reported_and_tried_again_with_the_same_seed`, `exosThatDoesNotRestartLeavesTheSeedToBeSentAgain` |
| A new root has no seed until one is sent | `test_a_new_root_has_no_seed_until_one_is_sent`, `sends the seed once and again only for a change or a new root` |
| The daemon passes the bytes on unchanged, keeps no copy and reports digest and reader key ID | `seedReachesTheApplianceOnceAndHealthNamesIt`, `refusedSeedKeepsTheInstalledOneAndIsNotQuoted` |
| A helper from before this port is not asked | `applianceWithoutTheSeedPortIsNotSentOne`, `sends nothing before the runtime is ready or to a helper without the port` |
| The gateway answers the route as unknown, for every kind of token | `unknown paths and methods fail before any private request` |
| The same values always give the same bytes, and the real helper reads what the server builds | `the same values give the same bytes, and every change others`, `the guest helper accepts it and reports the same two values` |
| After a lost answer the server reads health before it sends anything | `reads health before it sends again after a lost answer` |

The Python tests are in `Integration/tests/test_exos_bridge.py`, the Swift tests in `Tests/MacusTests/ExosRelayTests.swift`, and the server's in `server/test/macus/exos/` and `server/test/macus_web/runtime_test.exs`. The Swift tests run the real helper.

The helper's check of a reader key was compared with the crypto exOS uses on Erlang/OTP 28.5: for 28 keys, among them each point of low order and numbers at both sides of the ML-KEM modulus, both accepted and refused the same ones. That comparison is not part of the test suite, which runs on another OTP version.

## Choices

- **`pending`.** The helper notes a restart in `/run` before it replaces the file and removes the note after exOS restarted. Without it, a helper killed in between would report a seed that exOS does not have yet.
- **`systemctl reset-failed` first.** Without a seed file the exOS unit cannot start, and after several failures systemd refuses another start.
- **No stored state.** The server decides from health alone, so it keeps no record of a delivery.
- **`gateway_keys` in the helper's health is gone.** `seed` replaces it. Nothing on the Mac read it.

## Open

- A run on a real appliance: the real vsock port, `systemctl`, and exOS reading the new file.
- **The appliance image does not tell exOS to read the file.** It has to set `services.exos.seedFile` to `/var/lib/exos-seed/seed.json`.
- **Nothing chooses the host ID, domain, target and gateway name yet**, and nothing creates the signing key. Task 2.17 needs both. The host ID has to stay the same for the life of an installation, because exOS binds sealed content to it.
