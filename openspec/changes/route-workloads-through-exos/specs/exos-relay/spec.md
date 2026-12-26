# Spec Delta

## ADDED Requirements

### Requirement: Private exOS transport

The Swift runtime SHALL serve an owner-only Unix socket at `<state-dir>/exos.sock`, with no TCP listener.
- It SHALL relay each connection as its own stream through the flow-controlled relay to guest vsock port 8446.
- The guest helper SHALL accept that port only from host CID 2 and connect it to `exos-router` at `/run/exos-router/router.sock`.
- The relay MUST NOT parse, rewrite or buffer beyond its window the bytes it carries.
- After a protocol upgrade it SHALL copy bytes in both directions until either side closes, preserving half-close. This covers Incus exec and console WebSockets and Docker attach and exec hijacks.
- Only the Macus server SHALL open `exos.sock`. Clients reach exOS only through the authenticated gateway.

#### Scenario: Exec through the relay

- **WHEN** an authenticated Incus client opens an exec WebSocket on `incus.macus.internal`
- **THEN** the handshake crosses `exos.sock` and vsock 8446 to `exos-router`, and after the upgrade the frames and connection lifetime are preserved byte for byte

#### Scenario: Nested guest peer

- **WHEN** a process in a nested instance connects to vsock port 8446
- **THEN** the guest helper refuses the connection before any byte reaches `exos-router`

#### Scenario: Stalled stream

- **WHEN** one relayed Docker attach stops reading while output is still streaming
- **THEN** other `exos.sock` streams, control requests and health probes continue, and the stalled stream buffers at most one window in each direction

### Requirement: exOS readiness

Runtime health and status SHALL report exOS readiness separately from VM and server readiness, as `ready`, `starting`, `unavailable` or `incompatible`.
- Readiness SHALL come from `exos-router`'s readiness route through `exos.sock`, within a bounded deadline.
- `incompatible` SHALL mean an exOS whose router does not serve the protocol version this Macus requires, and SHALL name `macus runtime upgrade`.
- A degraded exOS MUST NOT make the outer runtime report not running.
- A degraded exOS MUST NOT block `/runtime` lifecycle operations.

#### Scenario: exOS starting after boot

- **WHEN** the VM is running and `exos-router` has not yet answered its readiness route
- **THEN** status reports the runtime running and exOS `starting`, and `/runtime` operations remain available

#### Scenario: Old appliance

- **WHEN** the guest helper does not serve vsock port 8446
- **THEN** exOS readiness is `incompatible`, status names `macus runtime upgrade`, and no request meant for exOS is sent by another path

### Requirement: No bypass when exOS is unavailable

Once the switchover is complete, Macus SHALL have no path to Incus or a Docker engine that bypasses exOS.
- While exOS is not `ready`, each surface already routed through exOS SHALL report `exos_unavailable` in its own protocol's error shape:
  - native Incus requests: an Incus error response with status 503;
  - Docker requests: a Docker error body with status 503;
  - MCP `execute` for exOS operations: a tool error. Combined `search` SHALL return local results and explicitly report the unavailable exOS source.
- Macus host operations and `/runtime` SHALL keep working.
- Recovery SHALL be appliance-level, through `/runtime`: restart, root upgrade, rollback to a previous root, and backup and restore. No recovery step SHALL require an Incus or Docker connection from the Mac.
- Workloads SHALL keep running while exOS is down.
- Macus MUST NOT retry or replay a request whose bytes reached `exos.sock`.

#### Scenario: exOS crashed

- **WHEN** `exos-router` stops answering and a client lists instances on `incus.macus.internal`
- **THEN** the client receives an Incus error with status 503 and code `exos_unavailable`, and no request reaches Incus by any other path

#### Scenario: Recovery while exOS is down

- **WHEN** exOS fails after a broken exOS release and the owner runs `macus runtime upgrade` or a root rollback
- **THEN** the operation runs through `/runtime` without exOS, preserves Incus data, and workloads that were running are still running afterwards

#### Scenario: Interrupted mutation

- **WHEN** the `exos.sock` stream for a Docker `POST /containers/create` breaks after the request body was sent
- **THEN** Macus returns a failure that says the outcome is unknown and does not send the request again

### Requirement: Signed request assertions

Macus SHALL authenticate callers before forwarding over `exos.sock`, except for the narrowly scoped server peers below and the preview tunnel in `gateway-names`. In both cases Macus authenticates itself to exOS and grants no general client authority.
- Macus SHALL sign each request and channel join under [`gateway-assertions`](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md). Its admission deadline SHALL stay within the caller's remaining budget.
- Macus SHALL remove all client-supplied `exos-*` headers and trailers before signing.
- The host Macus signs and sends SHALL be the canonical name of the API the request belongs to, whichever entry point the client used: `incus.<domain>` for native Incus and `docker.<domain>` for Docker, whether the request came on a control name, the gateway port or the Mac Unix socket. Macus SHALL replace the client's `Host` with that name before relaying, so the signed host and the exOS router's choice always agree.
- The gateway public key SHALL be written into the appliance seed, and the private key SHALL stay owner-private on the Mac.
- For an upgrade, the assertion SHALL cover the handshake request. Afterwards the stream's lifetime SHALL be bounded by revocation, not by the deadline.
- Macus SHALL close streams whose bearer credential it revokes within its documented bound.

#### Scenario: Forged assertion from a client

- **WHEN** a client sends its own `exos-assertion` header on a Docker request
- **THEN** Macus discards it and forwards only the assertion it signed for that client's principal

#### Scenario: Native Incus on the gateway port

- **WHEN** a trusted Incus client requests `GET /1.0/instances` on `127.0.0.1:8443`
- **THEN** Macus signs and sends the request with host `incus.macus.internal`, and the exOS router delivers it to `exos-incus-gateway`

#### Scenario: Docker over the Mac socket

- **WHEN** the docker CLI sends `GET /containers/json` with `Host: docker` over the Mac Unix socket
- **THEN** Macus signs and sends it with host `docker.macus.internal` as the owner principal

#### Scenario: Unauthenticated caller

- **WHEN** a caller with no valid certificate or bearer credential requests `/1.0/instances`
- **THEN** Macus denies it and opens no `exos.sock` stream

#### Scenario: Expired deadline

- **WHEN** a request's remaining budget is spent before Macus can open `exos.sock`
- **THEN** Macus fails it as timed out without sending it

### Requirement: Incus server peers

A peer without a client certificate MAY reach only the exact migration WebSocket and image-copy secret routes defined by the shared Incus gateway. Macus SHALL reject malformed selectors and cluster targets, and sign the request as `macus:incus-peer` with only `incus.native` and no client fingerprint. This principal SHALL have no certificate trust, owner or agent authority. The Incus gateway SHALL restrict it to these routes, verify the secret in constant time against the pending operation and project, and refuse before upgrade or privileged backend access on any mismatch. Admission and access logs SHALL redact secrets before this mode is enabled.

#### Scenario: Migration channel

- **WHEN** a peer presents the channel secret for a running migration in the selected project
- **THEN** the Incus gateway permits only that channel and rejects an exec or console secret or a different project

#### Scenario: Image-copy token

- **WHEN** a peer presents a pending image token for a different fingerprint, project or operation
- **THEN** the Incus gateway refuses without reading or writing the image

### Requirement: Certificate trust decided by exOS

For ordinary TLS clients of `incus.macus.internal` and `docker.macus.internal`, excluding the server peers above, Macus SHALL:
- request a TLS client certificate and prove possession of its key in the handshake;
- put the certificate's SHA-256 fingerprint in the assertion;
- leave trust and enrollment to exOS.

Macus SHALL keep no Incus or Docker client trust store. Enrollment tokens and certificate revocation SHALL be exOS operations that Macus relays for the owner. Bearer credentials for `/runtime`, `/mcp` and `/live` SHALL remain Macus's. Docker requests on the Mac's owner-only Unix socket, the default docker context, SHALL carry the owner principal without a certificate fingerprint.

#### Scenario: Untrusted certificate

- **WHEN** a client presents a certificate exOS has not trusted and requests `/1.0/instances`
- **THEN** Macus forwards the request with the fingerprint, exOS refuses it, and the client receives Incus's untrusted response

#### Scenario: Enrollment through the gateway

- **WHEN** the owner issues an Incus trust token with `macus server trust token issue`
- **THEN** Macus relays the issue request to exOS as the owner principal, and a client that later presents that token is trusted by exOS, not by a Macus store

#### Scenario: Revocation closes streams

- **WHEN** exOS revokes a certificate that has an open exec stream
- **THEN** exOS closes the stream, and Macus propagates the close to the client

### Requirement: Streamed bodies with a signed end record

Macus MUST NOT buffer a whole request body before forwarding it.
- A body that fits within the inline bound SHALL have its digest bound in the assertion.
- A larger or streamed body SHALL be forwarded with chunked framing as it arrives, with a SHA-256 computed in flight. Macus SHALL then end the body with the signed end record defined by `gateway-assertions`.
- A client body that ends early, exceeds its declared length or is interrupted SHALL end the upstream stream without an end record.
- exOS and its providers SHALL stage such a body and commit it only after the end record verifies and matches. A mismatch SHALL leave no change behind.
- After sending any part of a body, Macus SHALL report a missing response, a `502` or a `504` as an unknown outcome and SHALL NOT send the upload again.
- Until signed streamed uploads have been verified through the packaged exOS router and a verifying provider, Macus SHALL refuse a larger or streamed body on an exOS route before sending any of it, and SHALL NOT switch Docker or native Incus to exOS.

#### Scenario: Image import

- **WHEN** a client pushes a 2 GiB image to `/1.0/images` on `incus.macus.internal`
- **THEN** Macus streams it without holding more than its relay window, sends a matching end record, and the image is committed only after exOS verifies them

#### Scenario: Client disconnects mid-upload

- **WHEN** a Docker build context upload stops halfway
- **THEN** Macus ends the upstream stream without an end record, and no build or image results from the partial body

#### Scenario: Reply lost after an upload

- **WHEN** a provider commits an uploaded image and its reply is lost, so that the router answers `502`
- **THEN** Macus reports that the outcome is unknown and does not send the image again

#### Scenario: Large upload before verification

- **WHEN** a request with a 5 MiB body is sent on an exOS route before streamed uploads have been verified
- **THEN** Macus refuses it, and exOS receives nothing

### Requirement: Workload operations through exOS

MCP `search` SHALL return Macus host operations from Macus's own index, together with exOS results from `POST /catalog/search` for the caller's principal and scopes, each labelled with its source.
- Macus SHALL send every search to exOS when it is made and SHALL NOT cache or index exOS catalog results.
- Each source SHALL be searched with the caller's full result limit.
- Results SHALL be ordered with every host result first, then every exOS result, each source keeping its own index's order. Macus SHALL NOT compare or combine relevance scores across sources.
- Every result SHALL keep its source and operation ID, and `execute` SHALL route by that source.
- `execute` of an exOS operation SHALL be sent to `POST /executions` with the caller's assertion, and SHALL report exOS's state truthfully, including denial, pending approval with its execution ID, and failure.
- `execute` of a Macus host operation SHALL run locally.
- Macus SHALL NOT index, describe or execute Incus or Docker operations itself.
- Macus MUST NOT retry an execution whose request reached exOS.

#### Scenario: Search across both sources

- **WHEN** an agent searches "network" with a limit of 10, Macus's index has 2 matches and exOS returns 10
- **THEN** the result lists the 2 host operations first and then the 10 exOS operations in exOS's order, each labelled with its source, and no host result is dropped to make room

#### Scenario: Catalog change takes effect at once

- **WHEN** exOS withdraws a provider or the caller's scopes change between two searches
- **THEN** the second search reflects it, because Macus asked exOS again instead of answering from a copy

#### Scenario: Agent creates an instance

- **WHEN** an agent executes the exOS operation that creates an instance
- **THEN** Macus forwards it to `POST /executions`, exOS enforces policy and journals it, and the tool result is exOS's outcome

#### Scenario: Pending approval

- **WHEN** exOS answers an execution with `needs_approval`
- **THEN** the tool result reports the pending state and execution ID and does not claim success

#### Scenario: Host operation while exOS is down

- **WHEN** exOS is unavailable and an agent runs `macus_network_status`
- **THEN** the host operation runs locally, and search still returns host operations with exOS results reported unavailable

### Requirement: Live data from exOS Channels

`/live` SHALL keep its read-only contract and its own access checks.
- Workload topics SHALL relay exOS Phoenix Channels for the caller's principal:
  - `workloads:{target}` for instance lists;
  - `workload:{target}:{project}/{name}` for one instance;
  - `activity:{target}` for activity.
- The `workloads:{target}` and `workload:{target}:{project}/{name}` joins SHALL carry the `workloads.read` scope.
- For `activity:{target}`, Macus SHALL sign a fresh join for the socket's principal and target with `executions.read` and `api_version` set to `"1"` only when authorized for execution reads. exOS checks the current `read_own` grant for the gateway, principal and target and filters visible events. Macus SHALL NOT substitute its own identity or widen the caller's access.
- The runtime topic SHALL remain Macus's.
- Macus SHALL NOT observe Incus itself for `/live`.
- When exOS becomes unavailable, workload topics SHALL report it and resume by resubscribing, without inventing state.

#### Scenario: Instance list

- **WHEN** the native app subscribes to the instances topic on `/live`
- **THEN** Macus joins `workloads:{target}` with the app principal's assertion and relays its snapshots and updates

#### Scenario: Workload access alone does not authorize activity

- **WHEN** a caller with only `workloads.read` requests activity on the same target
- **THEN** Macus refuses the subscription without signing an execution read or relaying activity

#### Scenario: exOS restarts

- **WHEN** exOS restarts while a client watches an instance
- **THEN** the topic reports that it is unavailable, then resubscribes and sends a fresh snapshot without replaying invented events

### Requirement: Host integration driven by exOS

Published-port forwarding on macOS loopback SHALL follow publication events from exOS's activity feed, and SHALL use the existing guest loopback relay on vsock port 8445.
- Container DNS records and preview names SHALL come from exOS channels.
- Macus SHALL provision the shared-folder path table (Mac path, VirtioFS tag, guest path and read-only flag) to exOS whenever shares change and each time exOS becomes ready, so bind mounts are mapped by exOS.
- A missed event SHALL be repaired by resynchronising from the feed's cursor or a full snapshot.

#### Scenario: Compose publishes a port

- **WHEN** a Compose service publishes port 8080 through `exos-containers-gateway`
- **THEN** exOS emits the publication, and Macus forwards `127.0.0.1:8080` through vsock 8445 without reading Docker or Incus itself

#### Scenario: Shares changed

- **WHEN** the owner adds a share and restarts the runtime
- **THEN** Macus provisions the new path table to exOS before Docker bind mounts under that path are accepted

### Requirement: No workload libraries in Macus

After the switchover:
- The Macus server SHALL depend on neither `opsmaru_incus` nor `opsmaru_containers`.
- It SHALL contain no Incus or Docker client, executor, observer, trust store, coverage inventory or Docker engine implementation.
- `tama_dex` SHALL index only the Macus host operations document.
- The release SHALL be checked so that neither library is present in its lockfile or bundle.

#### Scenario: Release inspection

- **WHEN** the combined release is built after stage 3
- **THEN** its lockfile and bundled applications contain neither `opsmaru_incus` nor `opsmaru_containers`, and the check fails the build if either appears

### Requirement: Staged switchover with acceptance gates

The switchover SHALL happen in three stages, in order:
1. Agent operations and live data.
2. Docker.
3. Native `/1.0`.

Each stage:
- SHALL test the new route through exOS and retain the previous path for explicit rollback. Requests MUST NOT fall back.
- SHALL pass fixture tests.
- SHALL pass explicit opt-in hardware acceptance on isolated state before the old path for that surface is removed.

A failed stage SHALL preserve Incus data and the previous configuration. Rollback SHALL NOT grant agents direct access. Fixture results SHALL NOT count as hardware acceptance.

#### Scenario: Stage 1 create and recovery

- **WHEN** the agent receives a pending execution ID, the owner approves its exact create plan with `start: true` and the gateway loses the outcome after submission
- **THEN** the gateway recovers status by target and execution ID, with one native create, a running container in `/live` and a workload DNS answer
- **AND** agent exec, stop and delete attempts against the create-only provider and direct writes through legacy paths are refused before any native mutation

#### Scenario: Stage 1 outage and owner cleanup

- **WHEN** exOS stops while the container runs
- **THEN** workload execution fails closed, host operations remain available, workload topics report unavailability and names dependent on the unreachable feed return `SERVFAIL`
- **AND** after recovery the gateway resubscribes, refreshes snapshots and repairs DNS without replaying the create
- **AND** the owner can then stop and delete the test container through the existing native gateway, with separate lifecycle events and no governed cleanup execution

#### Scenario: Each client joins outage qualification at its cutover

- **WHEN** core is stopped during stage 2 and again during stage 3
- **THEN** Docker returns its 503 error in both stages, and native Incus returns its 503 error in stage 3
- **AND** previously routed surfaces still fail closed, workloads keep running and recovery restores admission without retrying interrupted writes

#### Scenario: Docker stage fails acceptance

- **WHEN** Docker through `exos-containers-gateway` fails hardware acceptance
- **THEN** Docker stays on the in-Macus path, `opsmaru_containers` is not removed, and no workload data is changed by the attempt

### Requirement: Upgrade inventory without an Incus bridge

Runtime upgrade SHALL compare the Incus inventory before and after replacing the root, as it does today.
- It SHALL read the names from a read-only inventory endpoint on the guest helper's host-only port. The endpoint returns project, instance, volume, network and profile names only.
- It SHALL NOT read them through an Incus bridge or exOS.
- The endpoint SHALL accept no other request, and SHALL NOT change any workload.

#### Scenario: Upgrade with exOS down

- **WHEN** exOS is unavailable and the owner upgrades the runtime
- **THEN** the inventory is read from the guest helper before and after, and the comparison reports any missing name as it does today

#### Scenario: Mutation attempt on the inventory endpoint

- **WHEN** a host request other than the inventory read reaches that endpoint
- **THEN** the helper refuses it without contacting Incus
