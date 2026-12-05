# Docker Published Ports

## Purpose

Make active TCP ports published by the managed Docker engine reachable from local macOS clients at predictable loopback addresses.

## ADDED Requirements

### Requirement: Owner enables loopback publication
Macus SHALL require explicit local owner enablement before opening Docker workload port listeners. It SHALL mirror supported active IPv4 TCP publications exclusively to `127.0.0.1` on macOS and SHALL leave the feature disabled by default.

#### Scenario: Explicit loopback publish
- **WHEN** forwarding is enabled and Docker reports an active `127.0.0.1:55432:5432/tcp` mapping
- **THEN** a macOS TCP connection to `127.0.0.1:55432` reaches the service on container port 5432
- **AND** Macus opens no listener for the mapping on a LAN address

#### Scenario: Default binding and Docker-assigned port
- **WHEN** an active publication uses the default IPv4 host address and Docker allocates its host port
- **THEN** Macus listens on the reported allocated port on IPv4 loopback

#### Scenario: Unsupported address or protocol
- **WHEN** Docker reports a UDP, IPv6 or non-loopback-specific host binding
- **THEN** Macus reports the unsupported mapping and creates no Mac listener for it

#### Scenario: Forwarding disabled
- **WHEN** the owner disables forwarding while a mapping exists
- **THEN** Macus closes its listeners and active relays and leaves the Docker workload running

### Requirement: Forwarding follows confirmed engine state
Macus SHALL reconcile its listeners from the managed engine's active publications after Macus start, after publication changes and after losing the event source. Macus SHALL revoke a stale listener and its sessions when the associated publication or engine is no longer confirmed.

#### Scenario: Start with existing publications
- **WHEN** Macus starts while Docker has an active mapping and forwarding is enabled
- **THEN** the listener converges on the engine-reported mapping without recreating or restarting the container

#### Scenario: Container replacement after event stream loss
- **WHEN** the engine event connection drops and a later snapshot shows that the old container was replaced
- **THEN** Macus closes the old session and uses only the confirmed replacement mapping for new sessions

#### Scenario: Engine stops during refresh
- **WHEN** the engine stops while a read of its running containers is in flight
- **THEN** Macus releases the affected listeners and sessions
- **AND** an earlier generation's result cannot reopen them

### Requirement: Local conflicts remain visible
Macus SHALL report binding status through owner-local Docker status and doctor. Failure to claim a host socket SHALL preserve the incumbent listener and SHALL be reported separately from Docker's publication.

#### Scenario: Another process holds a port
- **WHEN** Docker publishes a port already held by another macOS process
- **THEN** the existing process continues serving its socket
- **AND** Macus reports the conflict for the affected mapping and continues serving other available mappings

#### Scenario: Port becomes available
- **WHEN** the incumbent process releases a conflicted port and Docker still reports the same mapping
- **THEN** Macus reconciles and reports the new listener without requiring a workload restart

### Requirement: Bounded transparent TCP stream
Macus SHALL relay bytes in both directions with bounded resource use, propagate a one-direction shutdown without losing the remaining direction, and isolate a stalled connection from other data and control connections.

#### Scenario: A client reads after sending EOF
- **WHEN** a Mac client half-closes after sending a request
- **THEN** it can still read the application's complete response

#### Scenario: A busy relay and a health probe
- **WHEN** one forwarded client stops reading while another sends traffic and the owner queries runtime health
- **THEN** the active client and the health probe can still make progress and the stalled connection stays within its queue bound
