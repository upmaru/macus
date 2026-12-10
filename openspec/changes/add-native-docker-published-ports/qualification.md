# Native Docker published ports qualification

On December 9, 2026, all 18 checks passed on a disposable exOS LTS VM using the
`macus-docker` and `macus-containers` projects. The VM used the published
`exos-26.05-lts-2` appliance (kernel 6.18.65, Incus
`7.0.2-unstable-2026-11-27`) and one import of the published
`docker-engine-29.10.0-2` image. The Docker client used the authenticated Macus
gateway and successfully negotiated Engine API 1.57.

The signed Macus candidate was built from
`6e3e3fa890765227de710056d5dda9815c0f1cdf`. It used the published
`opsmaru_incus` 0.2.11 package and a private qualification build based on the
published `opsmaru_containers` 0.5.1 package with the six runtime files from
`5aa52efdde5d2d865f6c8f3cb37b28533bcf2c2e`. Release qualification still requires the
published Containers dependency and the canonical Macus checks.

| Docker request | Incus proxy on exOS | macOS listener |
| --- | --- | --- |
| `-p 127.0.0.1:55433:5432` | `tcp:127.0.0.1:55433` | `127.0.0.1:55433` |
| `-p 5432/tcp` | `tcp:0.0.0.0:49153` | `127.0.0.1:49153` |

In both cases the Docker ID resolved to a native Incus OCI instance with a
non-NAT, host-bound Incus proxy device targeting `tcp:127.0.0.1:5432` inside that
instance. The nested Engine listed no running containers. A local `psql`
connection created and read a marker on each instance. The Mac LAN address
refused each published port. Docker stop removed the matching Mac listener.
Docker start restored the same port, proxy and marker. After a full VM reboot,
the fixed workload recovered its original Docker ID, publication and marker
when started with Docker.

The two initial graceful shutdown attempts reached the LTS-2 60-second timeout.
Ordinary retries succeeded after 35.540 and 41.211 seconds. The teardown cleared
both workloads, their volumes and proxy devices, the Mac listeners, the
disposable launch jobs, and the fixture's state and VM disks. OrbStack retained
its original `127.0.0.1:55432` listener throughout.

The qualification runner's JSON report has SHA-256
`006d7e983c50c458d3697267cc95a5354d723ddfd31ade4719d21b40b8bb7e4c`.
The local package provenance receipt has SHA-256
`2211577ee0f1dab9fc1b0fec2cd10627376de0a9e4ab9c098b3b35182565a085`.


## Stock Compose cutover on December 10, 2026

All 18 hardware checks passed on one disposable published `exos-26.05-lts-2`
VM. Macus used the `macus-containers` and `macus-docker` projects and imported
the published `docker-engine-29.10.0-2` image once. Stock Docker Compose 5.8.0
used Macus's Docker context and automatic native placement without enrollment.
PostgreSQL ran as a native OCI instance with a named volume. The nested engine
held no test workload.

| Compose publication | Incus proxy on exOS | macOS observation |
| --- | --- | --- |
| `127.0.0.1:55432:5432/tcp` | `tcp:127.0.0.1:55432` | Macus reported `port_in_use`; the same OrbStack listener remained, and the test sent it no connections |
| `127.0.0.1:55433:5432/tcp` | `tcp:127.0.0.1:55433` | `psql` inserted and read a marker; the Mac's LAN address refused the connection |

Both guest devices used `bind=host`, `nat=false`, and the connection target
`tcp:127.0.0.1:5432` inside the OCI instance. Compose stop removed the Mac
listener at `55433`. Compose start restored the same native ID, proxy, port,
and SQL marker. `compose down --volumes` removed both projects' workloads,
volumes, temporary networking, and claims. The fixture's original file-open
error occurred before workload creation. The corrected fixture resumed the
same state and reused the imported engine. The final VM stop succeeded on the
second graceful attempt. Both isolated launch jobs unloaded and the test
state was removed. Installed Macus and OrbStack were untouched.

The signed qualification package used exact Macus
`0c359a919087394432841fbaab07f05c57b736a5`, published `opsmaru_incus` 0.2.11,
and a private Containers build based on the published 0.5.1 tar with the
runtime from `4bfa6bc3aff9c2271571b14787ba7dcd60735f7f`. The package receipt
SHA-256 is `b1948c2b03604a6fd24e80325d98a618cfd07e36c770b2c2587d31dd56336083`.
The completed hardware report SHA-256 is
`7fb78961f652a77c58399b659ec5cc6a5c02ff1bd1cdd8512833710729e37a2e`.
The release still requires a public Containers pin. This run exercised a
fixed port, a named volume, and Compose stop/start on a fresh no-share
installation. The broader cutover gates are tracked under
`default-native-compose`.
