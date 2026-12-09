# Nested TCP relay qualification

## Prototype on Apple Silicon

The December 9 isolated runs used exOS LTS `exos-26.05-lts-3` with Incus 7.0.2 and nested Docker 29.10.0. The Go TCP bridge was built from the opsmaru-containers PR #69 source with SHA-256 `062371e382f40b1ea054c0fc3115bfcbbd919e72a89f36b827bfbd18c816445d`. The bridge was staged only within the test engine for this experiment.

| Check | Observation |
| --- | --- |
| Engine inventory | Explicit TCP loopback at 55432, wildcard and loopback bindings on the same container, and independently assigned TCP and UDP host ports. Engine-loopback TCP connections succeeded. |
| Postgres | Mac loopback 55433 reached the engine publication on 55432, including after four seconds idle. The Mac LAN interface refused the connection. The existing OrbStack listener kept Mac port 55432. |
| Duplex | Both half-close directions preserved the remaining traffic and 8 MiB uploaded at about 50 MiB/s. |
| Released Incus client | Unpaused download delivered all 8 MiB. A 1.65-second pause ended at 475,136 bytes with a confirmed WebSocket receive queue overflow. |
| Opted-in Incus client at `19ee709` | Both unpaused and 1.86-second paused downloads delivered all 8 MiB and framed EOF. Bridge setup took 54–76 ms, unpaused transfer was about 68 MiB/s, and independent Docker and Incus requests completed during the pause in 357 ms. |
| Teardown | Test workloads and bridge processes were removed, the VM stopped normally and its launch jobs unloaded. |

The production relay has a five-second connection setup deadline, at most 32 concurrent TCP relays across all publications and at most eight per port. Each stream uses the bounded Incus connection and a one-hour maximum lifetime. A local socket write can wait up to 30 seconds. The setup figures above measure the bridge, before the production listener and its claim checks.

## Signed package on published exOS LTS

Macus source `7cbe59cb` ran in fresh exOS LTS `exos-26.05-lts-2` state with its own Docker context and Incus remote. The only engine import was the attested `docker-engine-29.10.0-3` dry-run archive, fingerprint `9791f54def0ca36097d6e374d251c20327b640ba0bb9a814e027ffc6aeef5cd9`, with the exact TCP helper from the prototype. The signed qualification package used Incus SDK source `a178bc7` and Containers source `d385a08`. Catalog and dependency pins for public distribution are pending.

| Check | Result |
| --- | --- |
| Postgres and addresses | The nested Compose database answered SQL on Mac `127.0.0.1:55433` and on Docker's assigned ephemeral TCP port. Macus reported `port_in_use` at 55432 and the OrbStack listener stayed active. The Mac LAN address refused the connection and the UDP mapping was reported as unsupported. |
| Idle and backpressure | The same PostgreSQL session answered after 65.002 seconds idle. A paused client received all 8,396,800 expected bytes while independent Docker 29.10.0 and Incus 7.0.2 requests completed. |
| Lifecycle | Compose stop/start preserved the container identity and removed/recreated its listener. A full Macus runtime restart changed the guest boot ID and recovered both existing mirrors. LTS-2 timed out on the first graceful stop at 60.075 seconds and stopped on the ordinary retry. |
| Withdrawal | Explicit disablement closed the Mac listeners and preserved the nested workloads. After re-enabling, Compose down removed the exact test workloads, volumes and listeners. Scoped Docker, Incus bridge and ACL inventories returned to baseline. |
| Cleanup | The final LTS-2 stop timed out at 60.041 seconds and stopped on the ordinary retry after 35.114 seconds. Both shutdowns finished without force. Disposable jobs, disks, clients, gateway and both Mac listeners were removed. |

`Integration/scripts/check.sh` passed, including 649 Elixir tests with no failures. Strict OpenSpec validation passed all 23 items.
