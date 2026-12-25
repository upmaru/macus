# Spec Delta

## Purpose

Lets unmodified Docker clients use Macus through its authenticated gateway, with a nested Docker engine that Incus hosts, without a second VM runtime and without changing Incus behaviour.

## ADDED Requirements

### Requirement: Gateway transport

The gateway SHALL offer a `transport` setting of `ssl` or `teals`, read at server start and defaulting to `teals`. Both SHALL use the same port, certificate and key files, trust store, ALPN and TLS 1.3, and present a client's certificate to gateway policy alike. Changing it MUST NOT change trust or workload data. On `teals`, Incus, runtime and MCP behaviour SHALL be unchanged, WebSockets SHALL still end on the client's `close_notify`, and revocation SHALL end streams within the same interval. On `ssl`, Docker routes MUST NOT be served. A server on `teals`, by default or by choice, whose gateway certificate key is one `teals` cannot use SHALL fail its gateway preflight naming the key and the `ssl` setting, and MUST NOT fall back to `ssl`. Enrolled client certificates whose keys `teals` cannot verify SHALL be reported when the server starts on `teals`.

#### Scenario: Incus client across a switch

- **WHEN** the gateway restarts from `ssl` to `teals`
- **THEN** an enrolled Incus client connects without re-enrollment and runs exec, console, events and file transfer

#### Scenario: Docker path on ssl

- **WHEN** the gateway runs on `ssl` and a client requests `/v1.57/containers/json`
- **THEN** it returns its unknown-path failure and no request reaches the engine

#### Scenario: Operator key teals cannot use

- **WHEN** the gateway uses an operator certificate with a P-521 key and `transport` is unset or `teals`
- **THEN** the gateway preflight fails naming the key and `--transport ssl`, and the server does not fall back to `ssl`

#### Scenario: Rollback

- **WHEN** the setting returns to `ssl` and the server restarts
- **THEN** Incus clients keep working and Docker routes are gone

### Requirement: Docker routes on the gateway

The server SHALL serve the Docker Engine API on its authenticated HTTPS gateway listener, using the gateway's address, port and TLS identity. It SHALL dispatch to the Docker relay exactly `GET` and `HEAD` `/_ping`, any method on paths beginning `/v<digits>.<digits>/`, and `POST /grpc` and `POST /session` carrying `Upgrade: h2c`. Dispatch SHALL run before the unknown-path fallback, and only while the gateway runs on `teals`. It MUST NOT change the handling of `/`, `/1.0`, `/runtime`, `/mcp` or any other path. The relay SHALL use `opsmaru_containers` and reach Incus only through the server's `opsmaru_incus` connection. Docker paths MUST NOT be prefixed or rewritten.

#### Scenario: Unmodified Docker client

- **WHEN** a Docker context with host `tcp://127.0.0.1:8443`, the gateway certificate as `ca`, and an enrolled Docker-scoped certificate and key runs `docker version`
- **THEN** the client negotiates through `/_ping`, sends versioned requests, and reports the engine's server version through the gateway

#### Scenario: Incus routes unchanged

- **WHEN** Docker is enabled and a standard Incus client uses the same gateway
- **THEN** discovery, REST and WebSocket requests on `/` and `/1.0` behave exactly as before

#### Scenario: Unversioned Docker path

- **WHEN** a client requests `/containers/json` without a version
- **THEN** the gateway returns its bounded unknown-path failure and no request reaches the engine

### Requirement: Docker credential scope

Docker routes SHALL require an enrolled gateway client certificate whose trust record includes the `docker` scope. Native Incus routes SHALL require the `incus` scope, and existing enrollments SHALL be treated as `incus`. A certificate without the required scope SHALL be refused before dispatch or upgrade. Docker routes SHALL refuse with a Docker-shaped 403. Runtime and MCP routes SHALL keep their bearer credentials. Docker certificates SHALL be enrolled through single-use enrollment with proof of the private key. Revoking a Docker certificate SHALL close its active Docker streams within the gateway's revocation interval.

#### Scenario: Incus certificate on a Docker route

- **WHEN** a client presents an enrolled Incus certificate without the `docker` scope to `/v1.57/containers/json`
- **THEN** the request is refused with a Docker-shaped 403 before the engine is dialed

#### Scenario: Docker certificate on an Incus route

- **WHEN** a client presents a Docker-scoped certificate to `/1.0/instances`
- **THEN** the request is refused before any guest stream opens

#### Scenario: Revoked during a stream

- **WHEN** the owner revokes a Docker certificate while `docker logs -f` is streaming through it
- **THEN** new requests with that certificate fail and the stream closes within the revocation interval

### Requirement: Nested engine lifecycle

The server SHALL ensure one Docker engine per state in Incus project `macus-docker` as instance `engine`, using `Opsmaru.Containers.Nested.ensure/3`. The project SHALL use the default project's images, profiles and networks, and keep its own storage volumes. The engine image SHALL be the prebuilt image pinned by Incus fingerprint in the package catalog, and it SHALL set `boot.autostart`. Lifecycle calls SHALL be serialized for each target. An uncertain create or start outcome SHALL be reconciled by observation and MUST NOT be replayed. Without a measured catalog entry the server SHALL report Docker as unavailable and MUST NOT substitute another image. Macus MUST NOT install packages inside the engine, delete the engine project, or replace the engine automatically when the catalog changes.

#### Scenario: First setup

- **WHEN** the owner route ensures the engine on a ready runtime with the pinned image in the default project and no `macus-docker` project
- **THEN** the project and engine are created from the pinned fingerprint, the engine runs dockerd, and the observed API range is returned

#### Scenario: Repeated ensure

- **WHEN** ensure runs again for an engine that is already running and owned
- **THEN** nothing is recreated and the same target and range are returned

#### Scenario: Outdated engine image

- **WHEN** the package catalog pins a different engine fingerprint from the one recorded for the running engine
- **THEN** status reports the engine image as outdated and the engine is left unchanged

### Requirement: Engine readiness

Admission SHALL use a `Docker.Capabilities` snapshot for the engine target with a monotonic expiry of at most 10 seconds. When the snapshot is absent or expired, a single refresh per target SHALL observe readiness within a bounded deadline. Concurrent requests SHALL wait on that refresh. A missing, stopped or unready engine, or a runtime that is not ready, SHALL produce a Docker-shaped 503 naming the state. No request SHALL reach the backend without a fresh snapshot. A Macus engine lifecycle change SHALL clear the snapshot for that target. A transport dial failure, or an engine failure before any response byte reaches the client, SHALL invalidate the snapshot and trigger the single refresh. That request SHALL then receive a Docker-shaped 503 naming the observed state, and MUST NOT be replayed.

#### Scenario: Engine stopped with no fresh snapshot

- **WHEN** the engine instance is stopped, the snapshot is absent or expired, and a client runs `docker ps`
- **THEN** the refresh observes the stopped engine, the client receives a 503 naming it, and no exec operation is created

#### Scenario: Engine stops while the snapshot is fresh

- **WHEN** the engine stops outside Macus less than 10 seconds after a successful refresh, and a client runs `docker ps`
- **THEN** the dial fails before any response is committed, the snapshot is invalidated, the client receives a 503 naming the stopped engine, the request is not replayed, and later requests are refused by admission without dialing until a refresh observes a running engine

### Requirement: Exec transport

The server SHALL dial dockerd with the exec bridge transport packaged in `opsmaru_containers`. The bridge helper SHALL be installed in the engine image. Each Docker client connection SHALL use its own engine stream and Incus exec operation, with no pooling or multiplexing. A client disconnect SHALL end its exec operation. Macus MUST NOT ship a private copy of the library's acceptance scripts.

#### Scenario: Client disconnect

- **WHEN** a client disconnects during a large archive download
- **THEN** the corresponding exec operation reaches a terminal state and no bridge helper remains for it

### Requirement: Bind path policy

The bind source callback SHALL accept only absolute, normalized macOS paths inside a configured Macus share, and SHALL map each to the same relative path under the share's guest mount `/mnt/tama-shares/<name>`. Each share SHALL be attached to the engine as an Incus disk device at its guest mount, with the share's access mode, so the mapped path is valid for nested containers and as the Incus disk source of native containers. Symbolic links SHALL be resolved on the host, and a source that does not exist yet SHALL be checked through its deepest existing ancestor. Paths outside every share, relative or non-normalized paths, and paths that resolve outside a share SHALL be denied with a Docker-shaped error naming the share requirement. Docker setup MUST NOT create, widen or change a share.

#### Scenario: Source inside a share

- **WHEN** `docker run -v /Users/me/src/app:/app` runs and `/Users/me/src` is the configured share `src`
- **THEN** the source is mapped to `/mnt/tama-shares/src/app` and the container sees the share's files at `/app`

#### Scenario: Source outside every share

- **WHEN** a bind source is `/Users/me/Documents` and no share contains it
- **THEN** the request is refused before reaching the engine and the error names the share requirement

#### Scenario: Symbolic link leaving a share

- **WHEN** a bind source inside a share is a symbolic link to a directory outside every share
- **THEN** the request is refused before reaching the engine and the error names the share requirement

### Requirement: Native containers

Once Macus locks an `opsmaru_containers` release with the native engine, a container create that the native engine can honour (`Native.eligibility/1`) and that carries no `com.docker.compose.project` label SHALL run as an Incus OCI application container in the project `macus-containers`, through `select_engine/2`. Other container creates SHALL run in the nested engine except where the native Compose enrollment requirement applies. Images and builds SHALL stay in the nested engine. The native project SHALL be separate from the engine's project and share its Incus connection, owner and identity. The release SHALL ship the library's init shim for linux/arm64, built from the locked package and checked against the library's digest, and SHALL record its digest in `macus-build.json`. Without a verified shim, creates SHALL run in the nested engine if the server confirms there is no Macus-owned native project. If the server finds a Macus-owned native project or cannot confirm its absence, Docker admission SHALL return a Docker-shaped 503. This preserves cross-engine name checks. Container creates and renames SHALL be serialized per target. Until that release is locked, every container SHALL run in the nested engine.

#### Scenario: docker run on Incus

- **WHEN** `docker run -d --name web nginx` runs with the native engine available
- **THEN** `incus list --project macus-containers` shows `web` as an OCI application container, and `docker ps` lists it

#### Scenario: Unenrolled Compose stays nested

- **WHEN** `docker compose up` creates containers for an unenrolled project
- **THEN** they run in the nested engine and `docker compose down` removes them

#### Scenario: Create native cannot honour

- **WHEN** `docker run -it ubuntu bash` runs with the native engine available
- **THEN** the container runs in the nested engine and the session is interactive

#### Scenario: Build then run

- **WHEN** `docker build -t app .` then `docker run --rm app` run
- **THEN** the image is built in the nested engine, handed to the native project once, and the container runs natively

### Requirement: Owner-local Compose placement

The private Docker record MAY carry a `compose_placements` JSON object that maps exact Compose project names to `native` or `nested`. Macus SHALL preserve the object when ensuring the Docker engine. Macus SHALL reject malformed placement before contacting Incus for ensure, including duplicate placement fields or duplicate project keys. Setup SHALL leave the recorded placements and routing unchanged.

#### Scenario: Preserve placement during ensure

- **WHEN** the owner-local Docker record contains valid Compose placement for one or more projects
- **THEN** ensuring the engine preserves every exact project key and placement without changing Compose routing

#### Scenario: Open existing Docker state

- **WHEN** the owner-local schema-1 Docker record omits Compose placement
- **THEN** Macus accepts it and ensuring the engine leaves placement absent

#### Scenario: Malformed Compose placement

- **WHEN** the owner-local Docker record contains invalid Compose placement
- **THEN** Macus reports invalid state before contacting Incus and preserves the original record

### Requirement: Native Compose enrollment

Macus SHALL expose an owner-authenticated runtime operation to enroll a newly generated exact Compose project name using the released library's verified native capabilities. Enrollment SHALL verify both engines' container, network and volume inventories and require the generated name to be unused. Enrollment SHALL serialize with all three create routes and publish the retained native placement before accepting creates for that name. Macus SHALL use the same placement across restart. A project enrolled for native SHALL refuse any create the native target cannot honor before either engine receives a mutation.

#### Scenario: Create a native Compose project

- **WHEN** an owner enrolls a fresh project on the qualified exOS target and runs Compose with that project name
- **THEN** its supported container, network and volume creates use the native engine and Incus exposes the project workload as OCI instances

#### Scenario: Preserved placement after a failed prerequisite

- **WHEN** a native project's qualified target is unavailable or a create requests an unsupported feature
- **THEN** Macus retains its placement and refuses that create before mutating either engine

#### Scenario: Enrollment cannot prove separation

- **WHEN** an engine's inventory is unconfirmed or the native project is incompatible
- **THEN** the operation refuses enrollment without creating Compose resources or changing their placement

### Requirement: Raw streams and half-close

Attach, attached exec, BuildKit `h2c` and WebSocket upgrades SHALL be relayed only after the engine's upstream handshake succeeds. The client SHALL receive the engine's upgrade response headers. A raw-stream request without an `Upgrade` header SHALL be refused with a Docker-shaped 400 before admission or dial, except a detached exec start, which SHALL be served as ordinary HTTP. A repeated request header SHALL reach the engine as separate values. A write shutdown from the client SHALL deliver write EOF to the engine while output continues to reach the client. Engine EOF SHALL shut down only the client's read side.

#### Scenario: Stdin EOF

- **WHEN** `docker exec -i CONTAINER sh -c 'cat; echo done'` reads a file from stdin through the gateway
- **THEN** the full input reaches the container, `done` is printed after input ends, and the command exits 0

#### Scenario: Attached run without stdin

- **WHEN** `docker run --rm IMAGE sh -c 'echo hello'` runs through the gateway
- **THEN** `hello` is printed and the command exits 0

#### Scenario: Detached exec

- **WHEN** `docker exec -d CONTAINER touch /tmp/x` runs through the gateway
- **THEN** the exec start is served as ordinary HTTP without an upgrade and the command runs

#### Scenario: Raw stream without an upgrade

- **WHEN** a client sends `POST /v1.57/containers/ID/attach` without an `Upgrade` header
- **THEN** it receives a Docker-shaped 400 and no exec operation is created

#### Scenario: BuildKit session

- **WHEN** `docker buildx build` uses the Docker driver through the gateway
- **THEN** `/grpc` and `/session` upgrade with `h2c`, each `X-Docker-Expose-Session-Grpc-Method` value reaches the engine as its own header, and the build completes

### Requirement: Silent Docker responses

An admitted ordinary Docker request whose body has arrived in full SHALL stay open while the engine sends nothing, until the engine answers or the request reaches its own deadline. The gateway's idle limit MUST NOT end it earlier. A caller that stalls while sending its request SHALL still be closed at the idle limit.

#### Scenario: Waiting for a container

- **WHEN** `docker wait` runs through the gateway and the container exits after the idle limit but before the request's deadline
- **THEN** the client receives the exit status, and the engine received the request once

#### Scenario: Stalled upload

- **WHEN** a Docker client stops sending partway through a request body
- **THEN** the gateway closes the connection at the idle limit

### Requirement: Docker engine stream lifetime

The transport between the gateway and the nested Docker engine MUST NOT end an ordinary or upgraded stream before the limit of its request. A readiness probe SHALL keep the shorter limit of the Incus connection. Ending a stream, revoking its certificate, or finding its client gone SHALL close the transport's channels.

#### Scenario: Attached command longer than a minute

- **WHEN** an attached command in the nested engine keeps writing for more than 60 seconds
- **THEN** its stream stays open until the command ends or the stream reaches its own limit

#### Scenario: Revoked during a stream

- **WHEN** a client's certificate is revoked while the engine is sending to it
- **THEN** the stream and its channels to the engine close

### Requirement: Native container stream lifetime

An attached command and a followed log of a native container SHALL have the limit that the same request has on the nested engine. Neither the time allowed for opening the stream nor the default lifetime of the Incus connection MUST end it earlier. Revoking the certificate SHALL close its channels.

#### Scenario: Attached command in a native container

- **WHEN** an attached command in a native container keeps writing for more than 60 seconds
- **THEN** its stream stays open until the command ends or the stream reaches its own limit

### Requirement: Docker failure isolation

The Docker dispatch, engine lifecycle and readiness SHALL run under their own supervision. Their failures, a missing catalog entry, or invalid Docker state SHALL produce only Docker-shaped failures, and MUST NOT make the gateway's Incus, runtime or MCP routes unavailable.

#### Scenario: Docker supervisor crash

- **WHEN** the Docker readiness process crashes repeatedly
- **THEN** Incus, runtime and MCP requests keep succeeding and Docker requests fail with Docker-shaped errors

### Requirement: Docker acceptance

Unit, protocol and fixture tests SHALL run without a VM and MUST NOT be reported as engine acceptance. Hardware acceptance SHALL require explicit opt-in, an isolated state directory, an isolated `DOCKER_CONFIG` and `INCUS_CONF`, and the library's pinned Docker CLI, Compose and Buildx versions. It SHALL cover these, through the installed server's gateway on `teals`:

- version
- pull
- run
- attached exec with stdin EOF
- attached run without stdin
- followed logs
- BuildKit build
- Compose up and down
- a bind mount inside a share, for a native and a nested container
- refusal outside a share
- a native `docker run`, `exec`, `logs -f`, `stop` and `rm`, an interactive `docker run -it` kept nested, and a Compose project kept nested
- scope refusal in both directions, and certificate revocation ending an active stream
- Incus, runtime and MCP behaviour on `teals`
- engine survival across a runtime restart
- concurrent Docker and Incus streams

Upload trials SHALL use fresh destinations, and every partial result SHALL be recorded.

#### Scenario: No false completion

- **WHEN** unit tests pass but the hardware run has not been performed
- **THEN** the Docker acceptance tasks remain unchecked and the change is not treated as complete
