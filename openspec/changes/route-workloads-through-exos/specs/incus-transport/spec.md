# Spec Delta

## MODIFIED Requirements

### Requirement: Local endpoints

The Swift runtime SHALL keep owner-only Unix sockets at `<state-dir>/runtime.sock` and `<state-dir>/exos.sock`, defaulting to `~/.tama/incus-mac`. Neither private endpoint SHALL listen on TCP.
- The Elixir server SHALL be the normal client connection boundary and the only client of `exos.sock`.
- Public endpoint discovery SHALL advertise the server's HTTPS endpoint and names, not private socket paths.
- After the native Incus switchover, the runtime SHALL NOT serve `incus.sock`.

#### Scenario: Endpoint discovery

- **WHEN** a client reads runtime status
- **THEN** it receives the public server endpoint and separate server, runtime and exOS readiness, and private Swift status names `exos.sock`

#### Scenario: No Incus socket after the switchover

- **WHEN** the runtime starts after the native Incus switchover
- **THEN** no `incus.sock` exists in the state directory and a stale one from an earlier version is removed

### Requirement: Transparent proxy

The private Swift transport SHALL relay bytes in both directions over vsock to `exos-router` without rewriting URLs, JSON, headers or WebSocket frames.
- Streaming and half-close SHALL be supported.
- The vsock hop SHALL carry each stream in per-connection flow-controlled frames whose payloads reproduce the original byte stream exactly.
- The runtime SHALL become ready only when live guest health advertises flow relay version 1.
- Identity, trust, assertions and body digests SHALL be handled by the server and exOS, not in this byte relay.

#### Scenario: Streaming exec

- **WHEN** a relayed Incus exec or event connection upgrades to WebSocket
- **THEN** frames and connection lifetime are preserved across the bridge

#### Scenario: Guest without the flow relay

- **WHEN** live guest health omits `flow_relay_version` or reports a version other than 1
- **THEN** the runtime fails readiness with an instruction to upgrade the appliance, opens no stream to the guest and deletes no runtime data

### Requirement: Host-only helper

The guest helper SHALL accept only host vsock CID 2. On distinct fixed ports it SHALL expose:
- `exos-router` through the flow-controlled relay (8446);
- a read-only health endpoint (8444);
- the guest IPv4 loopback relay (8445);
- a read-only Incus inventory endpoint returning names only.

After the native Incus switchover it SHALL NOT expose the Incus Unix socket. No helper endpoint SHALL accept guest shell commands or change a workload.

#### Scenario: Guest peer denied

- **WHEN** a nested guest connects to the helper
- **THEN** the connection is rejected before any byte is relayed

#### Scenario: Incus port closed

- **WHEN** the host connects to vsock port 8443 on an appliance after the switchover
- **THEN** nothing listens there, and no path to the Incus Unix socket exists from the host

### Requirement: Relay availability

Host relay I/O SHALL use bounded buffers and nonblocking readiness notifications, so idle streams cannot exhaust the workers needed for control requests or health probes.
- The flow-controlled relay SHALL keep every guest vsock descriptor drained regardless of client backpressure.
- It SHALL bound each direction to a fixed per-connection window and grant credit only after delivery to the local peer.
- On a protocol violation it SHALL abort only the offending connection.
- Fatal failure of any guest listener SHALL terminate the helper for supervisor restart. Transient accept errors SHALL be retried.
- Guest health SHALL require the `exos-router` relay listener to have started, and SHALL advertise the flow relay version.

#### Scenario: Idle streams

- **WHEN** many relayed streams remain idle or apply backpressure
- **THEN** control requests and health probes still complete, and duplex half-close remains supported

#### Scenario: Stalled reader

- **WHEN** one relayed client stops reading while its response is still streaming
- **THEN** other existing and new connections, control requests and health probes continue to complete, the stalled stream buffers at most one window per direction, and it resumes without loss once read

#### Scenario: Protocol violation

- **WHEN** a peer sends a malformed frame, data beyond its window, or data after end of stream
- **THEN** only that connection is shut down and other relays continue

#### Scenario: Listener failure

- **WHEN** a guest listener fails permanently while another has active clients
- **THEN** the helper exits promptly and cannot continue advertising healthy transport

## REMOVED Requirements

### Requirement: Shared client bridge reuse

**Reason**: Macus no longer embeds an Incus client. Shared operations run in exOS, so there is no typed client in Macus to share the bridge with.

**Migration**: Agent operations go to exOS `POST /executions` through `exos.sock`, with a signed assertion (`exos-relay`, "Workload operations through exOS").
