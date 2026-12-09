# Design

## Context

Macus runs the outer VM with Virtualization.framework. The managed nested Docker engine runs inside an Incus system container. `Macus.Docker.Dialer` already uses the packaged `Opsmaru.Containers.Transport.ExecBridge` to reach dockerd's Unix socket in that container through the private Incus transport. Docker's loopback HostIp belongs to the Docker host, which is the engine system container. The Incus VM's NAT address and the engine's bridge address cannot reach that loopback binding.

## Goals

- Keep the host listener in the supervised Macus server and keep VM access on its existing private Incus transport.
- Let Docker own actual port allocation, workload lifecycle and networking. A Macus listener represents a mapping Docker currently reports.
- Qualify slow readers, connection teardown and half-close on the real transport before choosing the production relay.

## Decisions

### 1. Activation and exposure

Store an explicit owner-local forwarding preference with the Docker setup configuration. A Docker certificate alone cannot change the preference. When forwarding is enabled, an authorized Docker client's active supported publications can create Mac loopback listeners. Mac applications connect to these ordinary TCP services with whatever authentication each application protocol provides.

Map empty or `0.0.0.0` IPv4 host bindings and the explicit `127.0.0.1` binding onto `127.0.0.1` on macOS. Use one IPv4 socket per allocated port. Ignore published metadata for protocols and addresses outside the initial contract, and expose those entries as unsupported in status. Bind neither a wildcard nor a LAN address. The plan requires no packet filter changes, root helper, container DNS or bridge route.

A Mac-side bind failure does not undo a Docker mutation. The system reports the Mac listener as conflicted, preserves the existing host application and retries on later reconciliations. In particular, a user can run both products with distinct free host ports while migrating one service at a time.

### 2. Reconcile the Docker engine's inventory

Under the Docker supervisor, subscribe directly to the configured engine's container events. Subscribe before taking the first snapshot and coalesce signals during a snapshot into another read. Use a bounded periodic full refresh for missed events and occupied-port retries. Read the running-container inventory and the engine-reported effective bindings. Use the actual allocated host port, including for range and ephemeral publications. Avoid deriving a target from a gateway request, an image's exposed ports, or user-supplied labels.

Dockerd sends the event response headers before registering the subscriber. Request its bounded event history so changes during registration can trigger another snapshot. This works even when the guest and Mac clocks differ. Before the event stream’s scheduled expiry, open a replacement and verify a fresh snapshot of the same engine while the old reader remains active. Retire the old reader after that snapshot and retain listeners and sessions whose claims are still confirmed. A genuine stream or snapshot failure revokes those claims.

Key ownership by engine generation and immutable container ID along with the actual binding. A successful snapshot replaces the desired set. If two distinct mappings claim the same Mac port, report the ambiguity and close that listener. When engine identity changes or a snapshot fails, close managed listeners and their sessions before reconciling against a fresh snapshot. Fence stale refreshes and dials across a runtime restart or stop. Use serialized listener ownership and bounded retry to avoid duplicate tasks and bind storms. Status records the last confirmed state and distinguishes disabled, unavailable, listening, conflict and unsupported. It reports an upstream connection failure separately from a successful local bind.

This keeps existing Docker mutation replies unchanged and covers publishes created before a server restart or through a different authorized client. A gateway-only hook would miss current engine state and would need to reconstruct Docker's port choices.

### 3. Qualify a dedicated loopback dial through the Incus exec bridge

Prototype an additive mode of the packaged bridge with a validated numeric port and a fixed destination of `127.0.0.1` inside the configured engine instance. Reuse the existing bounded exec stream and explicit end-of-stream framing. Keep the Unix socket dial and the Docker API transport separate in configuration. Only the local forwarding service can invoke the TCP relay, using a currently confirmed mapping from the same engine generation. Use the existing Incus client and a fixed argument vector. Give the helper no arbitrary address, socket path, project, instance or command input from any TCP peer. Accept a connection only while its mapping is current, and bound connection setup, concurrent sessions and queued bytes.

The engine catalog records whether the measured helper implements the TCP mode. Verify the running engine's base image and incarnation before discovery. Check the incarnation and the exact, unambiguous Docker claim on both sides of the relay handshake before forwarding any bytes. The forwarding connection opts into Incus WebSocket receive backpressure so a paused client can stop guest output reads at the socket while buffering stays bounded.

Spiking the existing exec transport avoids shipping a new guest network listener for the first candidate. Directly dialing the engine over the Incus bridge would miss explicit Docker-loopback binds. A guest-local Incus proxy socket remains a candidate if the measured exec overhead or stream behavior fails the gate. Revisit the design before implementation in that case.

### 4. Native Compose can supply another source later

The native Compose change already owns Incus proxy devices, ephemeral ports and the proposed `ports_changed/3` callback. Once those gates pass and the library ships support, Macus can add a second publication source and a native upstream while retaining a single Mac-side listener owner. The nested data path depends only on the existing Docker routing rule for publish and Compose requests.

## Risks and trade-offs

- Port collisions are observable after Docker has started the container. Report the failure of Mac exposure with its address and port, and keep Docker and Mac state separate in status.
- Reconciliation is eventually consistent. Measure direct start and Compose readiness, listener removal and a reconnect with missed events. Discard stale results and drop relays on identity change.
- An Incus exec per Mac connection adds process and stream cost. Gate on connection latency, independent Incus/API health under load, slow readers, and cancellation of both directions.
- A Mac listener presents the relay's engine-side source address to the service. Workloads that depend on original client address or LAN reachability need a separate contract.

## Migration plan

Existing installations retain Docker's current behavior until the owner enables port forwarding. Enabling scans already-running workloads. Disabling closes listeners and streams and leaves all workloads and volumes intact. A missing or incompatible helper reports forwarding as unavailable, without holding up Macus, Incus or the nested engine.
