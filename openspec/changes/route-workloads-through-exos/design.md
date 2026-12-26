# Design

## Context

**Macus today.** The Swift runtime owns the VM and serves `runtime.sock` and `incus.sock`. `incus.sock` is relayed through the flow-controlled relay to guest vsock 8443, which reaches the Incus Unix socket. The guest helper also serves:
- read-only health on vsock 8444;
- the guest IPv4 loopback relay on vsock 8445, used for published-port forwarding.

The Elixir server is the public gateway on `127.0.0.1:8443` (`add-elixir-server`), and it is also a workload host:

| Area | Modules | Library |
| --- | --- | --- |
| Native `/1.0` proxy, client trust and enrollment | `Macus.Proxy`, `Macus.Proxy.Trust`, `Macus.Proxy.Enrollment`, `Macus.Proxy.AccessLog` | `opsmaru_incus` gateway |
| Docker Engine API, nested and native engines, Compose | `Macus.Docker.*`, `Macus.Gateway.DockerHandler` | `opsmaru_containers` |
| Agent operations | `Macus.Dex.IncusExecutor`, `Macus.Dex.NativeExecutor`, `Macus.MCP.IncusHost` | `opsmaru_incus` operations |
| Live data | `Macus.Live.Instances`, `Macus.Live.Instance`, observers | `opsmaru_incus` events |
| Coverage tooling | `Macus.Incus.Coverage`, `Macus.Incus.Evidence`, `mix macus.incus.coverage`, `mix macus.incus.evidence` | `opsmaru_incus` inventory |

The runtime upgrade also reads Incus inventory names through the relay (`RelayIncusQuery`), so that it can check nothing went missing.

**exOS.** exOS runs inside the appliance as the governed execution host:
- governed Incus providers: upmaru/exos#5;
- the execution journal: upmaru/exos#9;
- gateway-only access, with Phoenix REST and Channels: upmaru/exos#10.

`add-routed-workload-providers` adds the Nix-built `exos-router`, a Caddy with its admin API off, listening on `/run/exos-router/router.sock`. It routes by host to:
- `exos-incus-gateway`: native `/1.0`, with its own trust and enrollment;
- `exos-containers-gateway`: the Docker Engine API from Incus;
- exOS core: catalog, executions, activity, policy, journal, admission and ingress CA routes.

The router admits each request through exOS core's `GET /admission`, which verifies the Macus assertion and journals the request. Providers report outcomes to the journal. `exos-incus` and `exos-caddy` are called by exOS with its own operations. The `-gateway` suffix marks a provider that serves a native protocol to clients through the router.

## Goals and non-goals

**Goals:**
- Macus authenticates, and exOS executes.
- One private transport carries every workload request, under one signed identity statement.
- Macus depends on neither workload library.
- Control and preview traffic get stable HTTPS names.
- Each surface switches over only after hardware acceptance.

**Non-goals:**
- The exOS side: the router, providers, admission, journal and Caddy adapter. That is `add-routed-workload-providers`.
- Browser trust of the root CA.
- LAN names.
- Changing Incus or Docker wire behaviour.
- A break-glass path around exOS.

## Decisions

### 1. One socket, one new vsock port

The Swift daemon serves `exos.sock` and relays each connection through the existing flow-controlled relay to guest vsock 8446. The guest helper connects 8446 to `/run/exos-router/router.sock`.

**Why 8446.** 8443 is the Incus bridge until stage 3, 8444 is health, and 8445 is already the guest loopback relay for published ports. An earlier architecture note named 8445 for exOS, but that port is taken.

**Why the existing relay.** Virtualization.framework services the whole vsock device on one queue, so a non-flow-controlled stream could stall every connection. The flow-controlled relay already solved that.

The relay stays a byte pipe. Assertions and digests are added by the server before the bytes enter it.

**Alternatives considered:**
- *Macus speaks to providers directly.* Rejected: it would bypass exOS admission and the journal.
- *A TCP port on the VM's NAT address.* Rejected: it would expose exOS to the vmnet network and lose the host-CID check.

### 2. No bypass, and appliance-level recovery

**When exOS is down, management is down.** That is the point of governance. A bypass would also need its own trust store, and it would let unjournaled changes through.

**Recovery stays possible without exOS.** Everything that recovers the appliance runs through `/runtime` and the Swift daemon, never through Incus from the Mac: restart, root upgrade, rollback to the previous root, and backups.

**The upgrade inventory check moves to the guest helper.** It is the one Swift use of the Incus bridge, and it needs only names. The guest helper serves those names on a host-only endpoint that accepts exactly one read. This keeps the inventory check working when exOS is the broken component.

**Workloads keep running.** Incus does not depend on exOS.

**Errors.** Each surface keeps its own protocol's error shape with the code `exos_unavailable`:
- Incus: `{"type":"error","error":"exos_unavailable: …","error_code":503}`;
- Docker: `{"message":"exos_unavailable: …"}` with 503;
- MCP: a tool error.

### 3. Assertions

For every forwarded request the server signs under [`gateway-assertions`](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md) (upmaru/exos#12). The same contract governs channel joins, key rotation and body integrity.

**Scope mapping:**

| Macus caller | exOS scopes in the assertion |
| --- | --- |
| Incus client on `incus.macus.internal` or the gateway port | `incus.native` plus the certificate fingerprint |
| Docker client, by TLS certificate or the Mac's Unix socket | `docker.engine`, plus the fingerprint when TLS is used |
| `/live` subscriber on `workloads:{target}` or `workload:{target}:{project}/{name}` | `workloads.read` |
| `/live` subscriber on `activity:{target}` | `executions.read` with `api_version` set to `"1"`. exOS also requires a current `read_own` grant for the gateway, principal and target |
| MCP caller | the operation scopes its bearer credential holds |

**Key distribution.** The public key reaches exOS through the appliance seed. The private key stays owner-private on the Mac. Rotate keys with an overlapping seed as defined by `gateway-assertions`.

**Server peers.** The restricted `macus:incus-peer` identity in `exos-relay` permits the Incus gateway to check migration and image-copy secrets without granting peer certificate trust. Keep this path disabled until secret-bearing queries are redacted from persistent metadata and logs.

**Client trust moves to exOS.** Macus requests a client certificate, proves possession through the TLS handshake and forwards the fingerprint, and exOS decides. That removes `Macus.Proxy.Trust` and enrollment. The migration and image-copy server-peer rules in `server-gateway` move with them, because only the Incus gateway can check those secrets against pending operations.

### 4. Large bodies

**Inline bodies.** Macus binds the exact bytes within the inline limit defined by `gateway-assertions`.

**Larger bodies.** Macus forwards a larger or streamed body with chunked framing as it arrives and hashes it in flight. It ends the body with the signed end record defined by `gateway-assertions`: a fixed 3,365 bytes with the length, the digest and the signature. It never holds more than the relay window.

**Commit on match.** Providers stage the body and commit only after the end record verifies. A broken or short body leaves nothing behind.

**Never sent twice.** After any body byte, a missing response, a `502` or a `504` leaves the outcome unknown: a provider may have committed before its reply was lost. Macus reports that and does not send the upload again.

**Why at the end.** Macus cannot know a streamed body's digest before sending it. Buffering 2 GiB images or build contexts to precompute the digest would cost memory and latency.

**Why not trailers.** Caddy does not pass them on: first [measured with 2.7.5](evidence/task-1.4-exos-client.md), then confirmed with the packaged 2.11.7 in upmaru/exos#73. `gateway-assertions` compares the end record with split trailers and with a second, finalizing request.

**Unavailable until verified.** Macus refuses a body above 4 MiB or of unknown length on an exOS route, before sending any of it, until upmaru/exos#71 has passed with the packaged router and a verifying provider. Docker builds, image loads and image imports need such bodies, so Docker and native Incus do not switch to exOS before then. Their current paths do not change.

### 5. One loopback `:443` listener split by SNI

macOS lets unprivileged processes bind ports below 1024, so the server can listen on `127.0.0.1:443` and `[::1]:443` without root. The split happens before any decryption:
- **Control names** terminate TLS in Macus. Then the existing authentication runs, followed by the assertion and the relay for native Incus and Docker.
- **Registered preview names** use the signed `exos-preview/1` upgrade on the apex ingress context specified by `gateway-names`. Macus waits for the 101 before copying the buffered ClientHello and TLS stream. Ingress Caddy terminates TLS with a certificate under the Macus intermediate.
- **Anything else** gets `unrecognized_name`.

The gateway port and the optional remote listener keep their path routes, so `/runtime`, `/1.0`, `/mcp`, `/live` and the Docker routes keep working without names or the resolver.

**Host must match SNI.** On a control name, a request whose `Host` differs from the SNI name gets `421 Misdirected Request`. Otherwise a client could complete TLS for `incus.macus.internal` and send a Docker request inside it, and the identity Macus checked would not belong to the API the request reached.

**One canonical host per API.** The exOS router routes by host and the assertion signs the host, so Macus always relays native Incus as `incus.<domain>` and Docker as `docker.<domain>`. On the gateway port it picks the name from the path route; on the Mac socket it is always `docker.<domain>`. The client's own `Host`, such as `127.0.0.1:8443` or `docker`, is replaced, never forwarded. The signed host and the router's choice therefore agree whatever entry point the client used.

**Name answers.** The DNS name server from `add-container-dns` answers:
- control names and previews with `127.0.0.1`;
- automatic names with their bridge addresses.

**Precedence.** Reserve control labels and the `default.<domain>` subtree against previews. Other previews take priority over automatic short names. The `<instance>.default.<domain>` alias keeps a shadowed default-project instance reachable.

### 6. One root CA and a constrained intermediate

**The root.** Macus generates a root CA. Its key stays in the login Keychain, or an owner-only file where Keychain access is unavailable to the headless launchd job; the spike in task 1.3 decides which. The root issues long-lived leaf certificates for the control names.

**Leaf rotation.** A leaf is not rotated silently, because Incus pins the leaf presented at `incus remote add`. Rotation is an owner action, and doctor reports pins that no longer match.

**The ingress intermediate.** Macus reads exOS's CSR with `GET /ingress/ca/csr`, signs an intermediate and installs it with `PUT /ingress/ca`. The intermediate carries name constraints:
- permitted: the workload domain;
- excluded: `incus.<domain>`, `docker.<domain>` and other reserved labels.

RFC 5280 constraints match a name and everything under it, so excluding the apex would exclude the whole domain. The apex therefore relies on the SNI split, which never passes a control name to the ingress. The constraints are defence in depth.

Docker contexts get the root CA. Browsers trust it only if the owner chooses to, which is a separate decision.

### 7. exOS drives Macus's host integration

These Macus features stay, and now consume exOS feeds instead of reading Incus and Docker:
- **Port forwarding** follows publication events and still forwards through vsock 8445.
- **Container DNS** records come from `workloads:{target}` and container events.
- **Preview names** come from `exos-caddy` lease events.
- **`/live` workload topics** relay `workloads:{target}`, `workload:{target}:{project}/{name}` and `activity:{target}`.

Macus provisions the shared-folder path table to exOS, so `exos-containers-gateway` can map Mac bind paths to guest paths. Every consumer resynchronises from a cursor or a full snapshot after a gap.

### 8. Staged switchover

The stages are ordered by blast radius and by the exOS work each one needs:

| Stage | Surface | exOS needs | Old path removed after acceptance |
| --- | --- | --- | --- |
| 1 | MCP operations and `/live` workload data, DNS records | exos#5, exos#9, exos#10 and the router | dex Incus and native executors, `Macus.MCP.IncusHost`, `/live` Incus observers |
| 2 | Docker on the gateway port, `docker.macus.internal` and the Mac Unix socket, plus port events and the path table | `exos-containers-gateway` | `Macus.Docker` except forwarding and the context, `opsmaru_containers` |
| 3 | Native `/1.0`, trust and enrollment, `incus.macus.internal` | `exos-incus-gateway` | `Macus.Proxy`, coverage and evidence tooling, `opsmaru_incus`, `incus.sock`, the daemon relay and guest vsock 8443 |

**Names and the CA** land with stage 1 for `macus.internal`. `docker.macus.internal` lands in stage 2, and `incus.macus.internal` in stage 3.

**Previews** follow once exOS ships `exos-caddy` and `add-local-ingress` is reconciled.

**Each stage keeps its old path until acceptance.** Acceptance is explicit opt-in hardware acceptance on isolated state, and it is recorded separately from unit and fixture results.

The stage 1 test starts the container as part of the approved `incus_instance_create` plan (`start: true`). An authorized client observes the running workload through `/live`. The agent cannot use the old executors, native Incus or Docker to recover a missing operation. Keep the old implementation available for an explicit stage rollback only. Never redirect a failed request or grant a governed principal direct access on rollback.

After recovery and feed resynchronization, the owner uses a separate trusted Incus client on the existing gateway port to stop and delete the test container. The journal follower records the lifecycle events and the requester Incus reports. Only stage 3 can prove native request admission through `incus.macus.internal`.

### 9. Requirements in other active changes

Several requirements here supersede text in changes that are not yet archived, so `MODIFIED` deltas cannot target that text yet. This change archives after `add-elixir-server`, `flow-controlled-incus-relay`, `add-docker-engine`, `default-native-compose`, `add-container-dns` and `cache-gateway-trust`. Before it archives, the deltas below are reconciled against the archived text (task 6.4).

| Change and requirement | Superseded by |
| --- | --- |
| `add-elixir-server` `server-gateway` "Public route contract" (shared library inside the server) | `exos-relay` "No workload libraries in Macus" |
| `add-elixir-server` `server-gateway` "Authentication before private transport access" (Macus admits migration and image-copy peers) | `exos-relay` "Certificate trust decided by exOS" |
| `add-elixir-server` `server-gateway` "Single-use certificate enrollment", "Listener-free shared library use" | `exos-relay` "Certificate trust decided by exOS", "No workload libraries in Macus" |
| `add-elixir-server` `mcp-service` "Cassette-namespaced operation sources" (Incus cassettes in Macus) | `exos-relay` "Workload operations through exOS" |
| `add-elixir-server` `client-cli` "Server remote registration" | `gateway-names` "Client trust setup" |
| `add-docker-engine` `docker-engine` engine and native-container requirements | `exos-relay`; exOS `exos-containers-gateway` |
| `cache-gateway-trust` `server-gateway` trust lookup requirements | removed with `Macus.Proxy.Trust` in stage 3 |
| `add-container-dns` `container-dns` "Workload names" record sources and precedence | `exos-relay` "Host integration driven by exOS", `gateway-names` "Name precedence and shadowing" |

`incus-transport` and `incus-client` are handled by deltas in this change. The `incus-client` capability is removed entirely.

[Container DNS decision 10](../add-container-dns/design.md) and the [staged DNS rules](../add-container-dns/specs/container-dns/spec.md) record the agreement for task 6.1. Task 6.4 still checks the archived requirements.

### 10. The server is the only exOS client

**Who connects.** Only the Elixir server talks to exOS. It signs each request, calls the exOS REST routes and joins the exOS Channels, then serves the results on its own surfaces. The Swift daemon carries bytes between `exos.sock` and vsock 8446 and never parses them. Macus.app stays a client of the public gateway: it sees exOS data only through `/live`, and the macOS adapter in `upmaru/opsmaru-desktop` follows the same Channels contract as the Swift reference client. Opsmaru follows the same pattern from its own Elixir server.

**REST: Mint over `exos.sock`.** The server already pins Mint and uses it over the daemon's Unix socket in `Macus.Runtime.Client`. The exOS client uses the same pattern: `Mint.HTTP.connect(:http, {:local, path}, 0, hostname: "macus.internal")`, so the router sees the exOS apex as the host. Mint gives the control this relay needs:
- request bodies are streamed, so the server can hash a large body as it sends it and append the signed end record;
- every request runs on a connection the caller owns, with an explicit deadline;
- nothing retries. A request that may have been sent is reported, never replayed.

Req and Finch were rejected because their pools and retry defaults would have to be disabled to keep those guarantees, and they add dependencies.

**Channels: a small Channels V2 client on `mint_web_socket`.** The server upgrades a Mint connection on `exos.sock` with `Mint.WebSocket` and speaks Phoenix Channels V2 JSON: join with a reply ref, the protocol heartbeat, leave, and reconnect with capped backoff, rejoining from the last delivered cursor in `?after=`. Each join carries its own assertion in the `JOIN` form that exOS defines. The client is the Elixir counterpart of the app's `ChannelClient`.

Slipstream was considered and rejected: it connects only to a host and port taken from a URL, so it cannot reach `exos.sock`. Running exOS on a TCP port instead was rejected in decision 1.

**One supervised connection per channel set.** A process under the server's supervisor owns the exOS socket and its joins, and fans events out to `/live` subscribers. When exOS restarts, the process rejoins and `/live` sends a fresh snapshot (task 2.2).

### 11. Search merges two indexes without comparing scores

Macus's index holds only its host operations after stage 1, and exOS's index holds the provider operations. A search asks both every time: exOS is not cached, so a policy change, a provider activation or withdrawal, or a scope change shows in the next search, and exOS stays the only place that decides what a caller may see.

The two indexes score results independently, so their scores are not comparable. Results are therefore ordered by a fixed rule:
- each source is searched with the caller's full limit;
- host results come first, then exOS results, each in its own index's order;
- each result keeps its source and operation ID, and `execute` routes by source.

Host results go first because they are few and always available, and an agent asking about the runtime should not lose them behind workload operations.

**Alternatives considered:**
- *Interleave by score.* Rejected: it would look precise while mixing unrelated scales.
- *Split one limit between the sources.* Rejected: a fixed split would drop relevant host results, or an adaptive one would depend on scores again.
- *Copy the exOS catalog into Macus's index.* Rejected: it would go stale and would make Macus decide what a caller may see.

## Risks and trade-offs

- **exOS is a single point of management failure.** This is accepted by design. Readiness, the `exos_unavailable` errors and `/runtime` recovery keep it diagnosable and recoverable, and workloads keep running.
- **One more hop for every request.** The router and admission add latency. Stage acceptance measures exec, file transfer, image import and Docker build against today's path.
- **Port 443 already held** by another local server. Names report unavailable and the gateway port still works.
- **Leaf pinning by Incus.** Rotation breaks pins. Leaves are long-lived, rotated only explicitly, and doctor reports pins that no longer match.
- **Name constraints cannot exclude the apex.** The SNI split covers it. Clients that ignore name constraints get only the SNI protection.
- **Cross-repository ordering.** Each stage depends on exOS work landing first. Stages are gated by exOS readiness reporting a protocol version, so an older appliance reports `incompatible` instead of failing obscurely.

## Migration

- **Stage 1** narrows the agent catalog to operations available through exOS for the target and Macus host operations. Command execution returns with governed instance access. Agent stop and delete require separate governed contracts. The owner's native clients retain their existing paths until their respective cutovers.
- **Stage 2** moves Docker to exOS and removes the in-Macus engine only after Docker acceptance.
- **Stage 3** keeps the gateway port's `/1.0` working. Existing gateway-trusted Incus certificates are exported to exOS trust once, as the owner principal, before `Macus.Proxy.Trust` is removed. The owner can re-register a remote by name with `macus client setup`.
- **The appliance.** An appliance that does not serve vsock 8446 needs `macus runtime upgrade`. Incus data is preserved throughout. A failed stage leaves the old path in place.

## Open questions

- **Approvals.** How does the owner approve a pending exOS execution: CLI, the native app, or both? And what happens while the app is closed?
- **Leaf certificate type.** Should control-name leaves be ECDSA P-256, for TEALS compatibility with Docker clients, or match the gateway's P-384?
- **Root CA storage.** Is the root CA key in the login Keychain reachable from the headless server job on every supported macOS version, or does the owner-only file become the default?
