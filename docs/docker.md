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

Compose stays on the nested engine. Standalone creates with options such as
`-it`, `-p`, an explicit `--platform`, user-defined networks, or named volumes
also use the nested engine. Existing containers stay in the engine that
created them. A state without a Macus-owned native project can use the
nested engine if the verified shim is unavailable. If the state already
has a Macus-owned native project, restore the matching Macus installation
to recover Docker access and preserve cross-engine container names.

Image pulls, tags, pushes, and builds go to the nested engine in the
`macus-docker` project. When a native container needs an image, Macus hands a
copy to its Incus project. The first native run of an image can take longer and
uses additional disk space.

## Shares and published ports

Mount an absolute path inside an explicitly configured Macus share. Macus
resolves symbolic links on the host and refuses bind sources outside the
configured shares. Both engines use the mapped guest path under
`/mnt/tama-shares/<name>`, which is what `docker inspect` shows for the source.
A read-only share remains read-only.

Docker publishes `-p` ports inside the nested engine. Those ports are currently
unavailable through macOS localhost.

## Version pins and stream limits

The installation pins exOS LTS `exos-26.05-lts-2` and Docker Engine image
`docker-engine-29.10.0-2` (Docker Engine 29.10.0, API 1.57). It uses
`opsmaru_containers` 0.4.0, `opsmaru_incus` 0.2.11, and `teals` 0.1.0.
The client qualification pins are Docker CLI 29.10.0, Compose 5.8.0, and
Buildx 0.39.1. `macus docker status` reports the detected versions and any drift.

Large uploads through the nested engine have intermittently stopped writing and
left partial destinations in prior qualification. Check the destination after
a failed upload.
