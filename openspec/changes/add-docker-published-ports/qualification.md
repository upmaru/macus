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

The deployment gate exercises the packaged image, owner CLI and reconciler together.
