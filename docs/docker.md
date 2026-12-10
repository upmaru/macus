# Docker on Macus

Macus serves the Docker Engine API on its existing HTTPS gateway when the
gateway uses the default `teals` transport. Enable Docker for your state by
following the engine image import and context setup in the
[CLI reference](cli.md#docker-client-setup). Once setup verifies the context:

```sh
docker --context macus version
docker --context macus run --rm busybox:1.37 echo hello
```

The `ssl` gateway setting disables Docker routes. Docker clients use a
Docker-scoped TLS certificate enrolled by setup. Use the Incus client separately
to inspect the guest.

## Where workloads run

An eligible standalone container runs as an OCI instance in the
`macus-containers` Incus project. Use `docker ps` and `docker inspect` as usual,
or inspect the native project directly:

```sh
incus list macus: --project macus-containers
```

An eligible standalone container with a supported IPv4 TCP `-p` binding
stays native when the Macus workload project is qualified for Incus proxy
devices. Standalone creates with options such as `-it`, an explicit
`--platform`, user-defined networks, or named volumes use the nested engine.
Existing containers stay in the engine that created them. A state without a
Macus-owned native project can use the
nested engine if the verified shim is unavailable. If the state already
has a Macus-owned native project, restore the matching Macus installation
to recover Docker access and preserve cross-engine container names.

Image pulls, tags, pushes, and builds go to the nested engine in the
`macus-docker` project. When a native container needs an image, Macus hands a
copy to its Incus project. The first native run of an image can take longer and
uses additional disk space.

## Native Compose

On a fresh exOS LTS installation with qualified native Compose and no
configured Mac shares, Docker setup enables native placement for new
projects. Run `docker --context macus compose up` with the usual project name.
Existing installations keep their placement. Use explicit enrollment there
to get a fresh native project, and save the generated name for subsequent
commands.

```sh
project_name="$(macus docker compose enroll myapp)"
docker --context macus compose -p "$project_name" up -d
docker --context macus compose -p "$project_name" ps
docker --context macus compose -p "$project_name" down
```

First explicit enrollment requires an empty Macus native workload project and
a state without configured shares. Existing nested projects can keep running.

The project keeps its placement across Macus restarts. The native engine
uses Incus-managed IPv4 bridges and ACLs for project traffic, and stores
native volumes in the guest ZFS pool. Compose can create resources before it
encounters an unsupported service option. An unsupported create returns an
error and keeps the project's placement. `docker compose down` removes its
containers and networks. Supported IPv4 TCP publications use Incus proxy
devices and can be mirrored to macOS loopback.

## Shares and published ports

Mount an absolute path inside an explicitly configured Macus share. Macus
resolves symbolic links on the host and refuses bind sources outside the
configured shares. Both engines use the mapped guest path under
`/mnt/tama-shares/<name>`, which is what `docker inspect` shows for the source.
A read-only share remains read-only.

To reach published Docker services from the Mac, run
`macus docker setup --forward-ports`. Macus mirrors confirmed native IPv4 TCP
publications made on `127.0.0.1` or `0.0.0.0` to the same port on
macOS `127.0.0.1`. With `docker run -p 127.0.0.1:55432:5432`, a PostgreSQL
container that qualifies for native publishing stays on Incus and is reachable
on the Mac at `127.0.0.1:55432` when that port is free. An Incus proxy device
handles the guest-side publication. First qualification requires an empty
Macus native workload project and a state without configured shares.
Docker-assigned ports use the number Docker reports. Nested Docker published
ports stay inside exOS. UDP, IPv6, other bind addresses, and Incus publications
created outside the Docker API have no Macus loopback listener.

Use `docker --context macus compose ps --format json` to see mappings for a
project. Compare its container IDs with
`incus list macus: --project macus-containers --format json` using the
`user.opsmaru.containers.id` instance configuration field. A Docker container with
no matching native instance belongs to the nested engine. For a project with
retained nested data, take an application-level backup and bring up an
eligible Compose project under a fresh name with a free Mac port and its own
volume. Restore the backup there and verify the data before removing the
original project or volume.

`macus docker status` and `macus doctor` report listeners, unsupported
bindings, and collisions. A port marked `conflict (port in use)` is already
owned by a macOS process. The Docker publication remains active in the
guest. Run `macus docker setup --no-forward-ports` to close the Macus
listeners and their open relays while the containers keep running. Macus
retains the preference across restarts and setup runs that omit both flags.
A forwarded TCP connection is bounded to one hour. Clients can reconnect
through the same listener while Docker continues to publish the port.

## Version pins and stream limits

The installation pins exOS LTS `exos-26.05-lts-2` and Docker Engine image
`docker-engine-29.10.0-2` (Docker Engine 29.10.0, API 1.57). It uses
`opsmaru_containers` 0.5.3, `opsmaru_incus` 0.2.11, and `teals` 0.1.0.
The client qualification pins are Docker CLI 29.10.0, Compose 5.8.0, and
Buildx 0.39.1. `macus docker status` reports the detected versions and any drift.

Large uploads through the nested engine have intermittently stopped writing and
left partial destinations in prior qualification. Check the destination after
a failed upload.
