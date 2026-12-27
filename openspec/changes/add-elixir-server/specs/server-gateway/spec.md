# Spec Delta

## Purpose

Gives local and remote Macus clients one authenticated public connection boundary while preserving the private native VM runtime and Incus protocols.

## ADDED Requirements

### Requirement: Public route contract

Macus SHALL expose /runtime, native discovery and /1.0/*, and one composed /mcp endpoint on its authenticated gateway. The shared `:opsmaru_incus` library SHALL run inside the server without its own endpoint or listener. The gateway MUST NOT require /incus aliases or modified clients; unknown paths SHALL return bounded failures.

#### Scenario: Native Incus paths

- **WHEN** an unmodified standard Incus client connects to the server
- **THEN** discovery, REST and WebSocket requests use native paths without a namespace rewrite or upstream client patch

#### Scenario: Public runtime path

- **WHEN** a client requests `/runtime/status` or deletes `/runtime` with explicit confirmation
- **THEN** the server uses the corresponding private `/runtime` route without requiring a version in the public URL

### Requirement: Authenticated local and remote HTTPS

The server SHALL support HTTPS on loopback and explicitly configured LAN/remote addresses. The default SHALL be loopback-only. Cleartext public HTTP, automatic wildcard binding and automatic router/firewall changes MUST NOT be enabled. Endpoint discovery SHALL identify the selected state's advertised HTTPS address and trust identity.

#### Scenario: Remote listener enabled

- **WHEN** the owner configures a LAN bind address, advertised HTTPS URL and matching TLS identity
- **THEN** authenticated remote clients can reach the same runtime, Incus and MCP routes through that address

#### Scenario: Invalid remote configuration

- **WHEN** the advertised identity cannot be validated or the bind address is already occupied
- **THEN** startup fails explicitly without falling back to cleartext, another user's listener or a silently different public endpoint

### Requirement: Authentication before private transport access

Except for bounded discovery, explicit certificate enrollment, migration server peers and image-copy server peers, native Incus requests SHALL require an enrolled TLS client certificate. A migration server peer (another Incus server dialing a migration operation's WebSocket with a channel secret) SHALL be admitted only when the named operation is a running migration in the guest Incus whose channel secrets include the presented secret, never an exec or console session, and an explicit project selection SHALL match the operation's. An image-copy server peer (another Incus server pulling an image from the gateway or pushing one into it, on the shared gateway's exact image secret routes) SHALL be admitted only when its secret matches, in constant time, an image token or operation pending in the guest Incus for that fingerprint, project or operation, because the guest treats the gateway's socket as trusted and does not check the secret itself. Runtime and MCP requests SHALL require valid scoped per-user bearer credentials. Authorization SHALL occur before privileged backend access and upgrades. Anonymous discovery SHALL reveal only gateway identity and protocol information, never runtime configuration or guest data.

#### Scenario: Untrusted local client

- **WHEN** a client on localhost presents an untrusted certificate or invalid bearer token
- **THEN** the request is denied and no privileged request reaches either Swift socket

#### Scenario: Unauthorized upgrade

- **WHEN** an unauthenticated caller requests an Incus WebSocket upgrade
- **THEN** the server denies the handshake before opening an upstream connection

#### Scenario: Migration server peer

- **WHEN** another Incus server without a gateway certificate opens an operation WebSocket with a secret
- **THEN** it is admitted only if the operation is a running migration in the guest with that channel secret, and otherwise, including for exec and console sessions, denied before the channel reaches the guest

#### Scenario: Image-copy server peer

- **WHEN** another Incus server without a gateway certificate requests an image's info or export, an image upload or its operation wait with a secret
- **THEN** it is admitted only if the secret matches an image token or operation pending in the guest for that image, project or operation, and otherwise denied before backend access

#### Scenario: Insufficient scope

- **WHEN** a read credential requests a runtime mutation or workload mutation
- **THEN** access is denied before dispatch with a stable permission failure

### Requirement: Gateway credential lifecycle

The owner SHALL be able to enroll and revoke client certificates and issue and revoke scoped bearer credentials without modifying workload data. Credential material SHALL remain owner-private outside installed packages. Guest certificate enrollment MUST NOT grant gateway access implicitly. Revocation SHALL prevent new requests and close associated long-lived streams within a documented bound.

#### Scenario: Certificate revoked

- **WHEN** the owner revokes an enrolled Incus client certificate
- **THEN** subsequent HTTP and upgrade requests fail and its active gateway streams close within the configured revocation interval

#### Scenario: Private material retained

- **WHEN** the package is upgraded or uninstalled
- **THEN** private keys and trust metadata are preserved outside the package, are absent from logs and normal JSON output, and are not regenerated silently

### Requirement: Single-use certificate enrollment

Certificate enrollment by a client not yet trusted SHALL require a valid expiring single-use gateway enrollment token and proof of the presented certificate's private key. Enrollment SHALL update only gateway trust and MUST NOT open a guest stream. Consumed, expired or invalid tokens SHALL fail without granting access. Administrative trust operations SHALL require an enrolled owner-admin identity.

#### Scenario: Native client enrollment

- **WHEN** a standard Incus client presents a valid enrollment token and its certificate
- **THEN** the gateway records that certificate exactly once using native enrollment response shapes and subsequent authenticated requests can use it

#### Scenario: Enrollment token replay

- **WHEN** a second client reuses a consumed or expired enrollment token
- **THEN** enrollment is denied before any privileged backend access or additional certificate trust is committed

### Requirement: Native Incus payload and identity handling

The gateway SHALL preserve workload paths, queries, bodies, status codes, operation handles, ETags and streaming semantics. HTTP hop-by-hop handling and explicitly documented gateway TLS identity, advertised-address and certificate-trust metadata SHALL be the only exceptions. Generic workload response rewriting and guest-network endpoint advertisement MUST NOT be used to implement gateway identity.

#### Scenario: Conditional update

- **WHEN** a standard client sends a project-scoped request with an If-Match header
- **THEN** Incus receives that query and condition and its conflict or success response is preserved

#### Scenario: Transport identity

- **WHEN** a standard client inspects server identity or manages gateway client trust
- **THEN** the response represents the public gateway TLS identity and trust store, and guest-internal certificates or addresses cannot redirect the client around the gateway

### Requirement: Bounded streaming and protocol upgrades

The gateway SHALL support streaming request/response bodies, Incus WebSocket exec, console and events, and other native upgrade streams. It SHALL preserve binary data, protocol control messages, applicable half-close and disconnect behavior. Buffers and concurrent streams SHALL be bounded; idle streams MUST NOT starve runtime or health requests. The idle limit SHALL count bytes in either direction, so it MUST NOT end a response that is still being sent. A native response with no bytes in either direction, or a caller that stalls while sending its request, SHALL still end at that limit. The guest's WebSocket pings SHALL count as bytes. The gateway SHALL ping every WebSocket client at least every 10 seconds, on its own and not by forwarding the guest's pings. A WebSocket client that sends nothing for about 2 minutes SHALL be closed and return its slot, even while the guest keeps pinging. On a connection that the guest does not ping, a client's answers SHALL keep a quiet connection open, and a client that never answers SHALL be held to the idle limit instead. Every native exchange SHALL end 24 hours after it starts, even if it is still active. A server admitted only by the secret of a copy SHALL lose access after 1 hour. TCP keepalive SHALL be on for every accepted connection, so that a client that vanished does not hold its slots for the whole lifetime.

#### Scenario: Download that outlasts the idle limit

- **WHEN** a native download keeps sending for longer than the idle limit and the client only reads
- **THEN** the client receives the whole body on that connection, and the guest received the request once

#### Scenario: Response that goes quiet

- **WHEN** a native response sends nothing for the idle limit
- **THEN** the gateway closes the exchange

#### Scenario: Shell left at its prompt

- **WHEN** an interactive command produces no output for longer than the idle limit while the guest pings both of its connections
- **THEN** both connections stay open and still carry input and terminal control

#### Scenario: Quiet event stream

- **WHEN** an event stream has no events for longer than 30 seconds and its client answers pings
- **THEN** the client receives a ping at least every 10 seconds and the stream stays open

#### Scenario: Client that vanished from a shell

- **WHEN** a shell's client stops sending anything, without closing its connections, while the guest pings them
- **THEN** the gateway closes the connections after about 2 minutes and returns their slots

#### Scenario: Interactive command

- **WHEN** a standard client attaches stdin, terminal output and control streams to a guest command
- **THEN** data and terminal control pass through the gateway without Phoenix-specific framing or whole-stream buffering

#### Scenario: Slow consumer

- **WHEN** a client stops consuming a long-lived stream
- **THEN** backpressure is bounded and unrelated authenticated status requests remain responsive

### Requirement: Availability and failure isolation

Server availability SHALL be distinguishable from VM and Incus readiness. The server SHALL remain usable for authorized runtime inspection while the guest is absent, stopped, booting or failed. Server restart MUST NOT stop the VM. Backend loss SHALL produce explicit bounded failures and SHALL NOT automatically replay potentially accepted mutations. The gateway SHALL keep the caller's connection open until a dispatched runtime or Docker engine request is answered or reaches its own deadline, even when the caller sends nothing meanwhile. A caller that stalls while sending its request SHALL still be closed at the listener's idle limit.

#### Scenario: Request that outlasts the idle limit

- **WHEN** an authorized runtime upgrade takes longer than the listener's idle limit and the caller only waits
- **THEN** the caller receives the upgrade's result on the same connection, and the runtime service received the request once

#### Scenario: Guest stopped

- **WHEN** the guest is stopped while the gateway is running
- **THEN** runtime status and start remain available and workload requests report unavailable rather than claiming readiness

#### Scenario: Server restart

- **WHEN** the server process crashes and its supervisor restarts it
- **THEN** Swift retains VM ownership, the VM is not restarted or deleted, and new requests reconnect to the existing private endpoints

### Requirement: Separate body handling

MCP and transparent Incus requests SHALL retain their required body handling and MUST NOT pass through a common JSON decoder that consumes or changes their bytes. Runtime requests SHALL retain their own bounded framing and configuration validation. Incus traffic MUST NOT inherit the private control API's single-request or body-size restrictions.

#### Scenario: Binary upload

- **WHEN** an Incus client uploads a binary image larger than the runtime request limit
- **THEN** the gateway streams the upload to Incus without decoding it as JSON or applying the runtime body limit

### Requirement: Public connection ownership

The published client contract SHALL identify the gateway as the normal connection point. Runtime responses SHALL identify the public endpoint and readiness without directing clients to private Swift socket paths. The private sockets SHALL remain same-user implementation transports rather than a separately advertised client service.

#### Scenario: Endpoint discovery

- **WHEN** a client reads public runtime status
- **THEN** it receives public connection information and independently reported server/runtime readiness without backend credentials or socket paths

### Requirement: Listener-free shared library use

The gateway SHALL use the pure `:opsmaru_incus` library inside its existing server process. The dependency SHALL start no process, endpoint or listener of its own, and ambient PHX_SERVER or PORT settings MUST NOT enable another listener. Native relay mechanics MAY come from the shared gateway component; public routing, host policy, trust state and gateway identity SHALL remain Macus-owned.

#### Scenario: Library loaded at startup

- **WHEN** Macus starts with the shared library loaded and ambient server environment variables present
- **THEN** only the Macus public endpoint starts and no dependency-owned endpoint process or port is opened

### Requirement: One configured local target per Macus endpoint

The composed endpoint SHALL use Macus's configured runtime and Incus backend. Arbitrary request addresses SHALL not select independent hosts. Gateway restart or shared worker restart MUST NOT start, stop or delete the Swift VM or its workloads implicitly.

#### Scenario: Shared worker recovery

- **WHEN** host-supervised client workers restart while Swift owns a ready VM
- **THEN** the same VM and workload state remain available through the existing private transports
