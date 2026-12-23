# Docker on Macus

Use your normal `docker` commands and run the containers on Macus. First follow [Docker client setup](cli.md#docker-client-setup). Then try it:

```sh
docker --context macus version
docker --context macus run --rm busybox:1.37 echo hello
```

`--context macus` tells Docker to use Macus. Your other Docker contexts keep working. To use Macus every time, run `macus docker setup --docker-set-default`.

## What works today

| | |
| --- | --- |
| Running single containers | Yes |
| Compose | Yes. See [Compose projects](#native-compose) |
| Building, pulling, tagging and pushing images | Yes |
| Using a folder from your Mac | Only a folder you [share with Macus](#shares-and-published-ports) first |
| Opening a container's port on your Mac | Only some ports, after you [turn it on](#shares-and-published-ports) |
| Large uploads through the nested engine | Not reliable. Some have stopped partway and left an incomplete file. After a failed upload, check the file |

## Where workloads run

Macus runs your Docker containers in one of two places. It chooses for you, and `docker ps` and `docker inspect` show both.

- **Natively, on Incus.** Each container is an Incus instance. You can also see it with `incus`.
- **In the nested engine.** This is a normal Docker Engine that runs inside Macus. Images are always pulled, tagged, pushed and built here.

It matters mainly for published ports: only containers that run natively can open a port on your Mac.

A single container runs natively when it can. It runs in the nested engine when you use options such as:

- `-it`
- `--platform`
- your own Docker networks
- named volumes

A container stays where it was created. To list the ones that run natively:

```sh
incus list macus: --project macus-containers
```

The first native run of an image can take longer and uses more disk space, because Macus copies the image from the nested engine to Incus.

### How Macus chooses

- Native containers are in the `macus-containers` Incus project. The nested engine is in `macus-docker`.
- A container that publishes an IPv4 TCP port with `-p` runs natively only after Macus has set up its project for published ports. The first time, that needs an empty `macus-containers` project and no shared folders.
- Incus proxy devices carry native published ports out of the container. Native Compose networks are Incus-managed IPv4 bridges, with ACLs that control the project's traffic.
- Running natively needs a small helper that comes with Macus. If Macus can't verify the helper, containers run in the nested engine.
- If Macus can't verify the helper but has already made its native project, Docker stops working instead. Install the matching Macus version again to fix it. This keeps container names unique across both places.

## Native Compose

Run Compose as usual:

```sh
docker --context macus compose up
```

**On a new installation**, new projects run natively. This needs Macus to have set up native Compose when you ran Docker setup, and no shared folders.

**On an older installation**, projects stay in the nested engine. To run a new project natively, ask Macus for a project name and use it each time:

```sh
project_name="$(macus docker compose enroll myapp)"
docker --context macus compose -p "$project_name" up -d
docker --context macus compose -p "$project_name" ps
docker --context macus compose -p "$project_name" down
```

Save the name. You need it for every later command. The first time you do this, `macus-containers` must be empty and Macus must have no shared folders. Your existing projects can keep running.

Good to know about native projects:

- A project stays where it was created, also after Macus restarts.
- If a service uses an option that native Compose doesn't support, you get an error. Compose may already have created other parts of the project. The project doesn't move to the nested engine.
- `docker compose down` removes the project's containers and networks.
- Volumes are stored inside Macus, on its ZFS storage. Networks are IPv4 networks that Incus manages.
- Published IPv4 TCP ports can be opened on your Mac.

## Shares and published ports

### Use a folder from your Mac

Containers can only use folders you have shared with Macus. A path outside those folders is refused, even through a symbolic link.

Mount the folder by its full path on your Mac:

```sh
docker --context macus run --rm -v /Users/me/project:/app busybox:1.37 ls /app
```

`docker inspect` shows the path inside Macus instead: `/mnt/tama-shares/<name>`. A read-only share stays read-only.

There is no `macus` command to add a share yet. You add it to the runtime configuration through the [runtime API](api.md#host-prerequisites), while Linux is stopped.

Shared folders don't work together with native Compose or native published ports yet:

- If you share a folder before you first run Docker setup, Compose projects run in the nested engine.
- If you share a folder later, new Compose projects can fail with `Could not confirm placement`.

### Open a container's port on your Mac

Turn it on once:

```sh
macus docker setup --forward-ports
```

Then publish a port as usual. Here PostgreSQL is reachable on your Mac at `127.0.0.1:55432`:

```sh
docker --context macus run -d -e POSTGRES_PASSWORD=example -p 127.0.0.1:55432:5432 postgres
```

This works when all of these are true:

- The container runs natively. Ports of containers in the nested engine stay inside Macus.
- The port is IPv4 TCP, published on `127.0.0.1` or `0.0.0.0`. UDP, IPv6 and other addresses are not opened on your Mac.
- You published it with Docker, not with Incus.
- Nothing else on your Mac uses the port.

Macus only listens on `127.0.0.1`, so other computers can't connect. If you let Docker choose the port, use the number Docker shows.

To see which ports are open, run `macus docker status` or `macus doctor`. `conflict (port in use)` means another program on your Mac has the port. The container keeps running, and its port still works inside Macus.

One connection lasts at most an hour. Your program can then connect again.

To turn it off, run `macus docker setup --no-forward-ports`. This closes the ports and their open connections. Your containers keep running.

Macus remembers your choice when it restarts, and when you run `macus docker setup` without either option.

### Move a project out of the nested engine

To check where a Compose project runs, list its containers and the native instances:

```sh
docker --context macus compose ps --format json
incus list macus: --project macus-containers --format json
```

Each native instance has its Docker container ID in the configuration field `user.opsmaru.containers.id`. A container without a matching instance runs in the nested engine.

Macus doesn't move data between the two. To move a project yourself:

1. Back up the data with the application's own tools, such as `pg_dump`.
2. Start the project under a new name, with a free port and its own volume.
3. Restore the backup there and check the data.
4. Only then remove the old project or its volume.

## Version pins and stream limits

This version of Macus is tested with:

| | Version |
| --- | --- |
| Docker Engine image | `docker-engine-29.10.0-2` (Docker Engine 29.10.0, API 1.57) |
| Docker command | 29.10.0 |
| Compose | 5.8.0 |
| Buildx | 0.39.1 |
| Linux image | `exos-26.05-lts-2` |
| Libraries | `opsmaru_containers` 0.5.3, `opsmaru_incus` 0.2.11, `teals` 0.3.0 |

`macus docker status` shows the versions you have and marks any that differ.

Docker needs the gateway's normal connection setting, `teals`. If you changed it with `macus server config set --transport ssl`, Docker doesn't work.

Docker setup makes a certificate that only allows Docker. To look inside Macus itself, use `incus`.
