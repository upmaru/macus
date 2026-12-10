## ADDED Requirements

### Requirement: Standalone native Docker port publishing

Macus SHALL keep an eligible standalone container with a supported IPv4 TCP publication native in a qualified Incus project. It SHALL use Incus proxy devices to enforce the native publication lifecycle.

#### Scenario: Create native PostgreSQL with a fixed TCP publication

- **WHEN** Docker creates and starts an otherwise eligible standalone PostgreSQL container with an explicit IPv4 loopback port binding in a qualified project
- **THEN** the workload is an Incus OCI instance and its matching native proxy device is active

#### Scenario: Active Docker-allocated port

- **WHEN** Incus reports a running native Docker container with a confirmed automatically allocated TCP publication
- **THEN** Macus uses the actual published port for that container

### Requirement: Mirror confirmed native publications on macOS loopback

When owner-local forwarding is enabled, Macus SHALL mirror a confirmed native IPv4 TCP publication at the published port on macOS IPv4 loopback. It SHALL route the stream through the matching guest Incus proxy and revoke it when the native claim can no longer be confirmed.

#### Scenario: PostgreSQL from macOS

- **WHEN** a Mac client connects to the loopback port of an active, confirmed native PostgreSQL publication
- **THEN** the deployed relay delivers PostgreSQL traffic through the workload's native Incus proxy device

#### Scenario: Stopped native workload and occupied port

- **WHEN** either the native workload stops or another Mac process occupies the published socket
- **THEN** Macus releases or declines the affected listener and preserves any incumbent process

#### Scenario: Separate source failures

- **WHEN** an otherwise healthy native publication remains confirmed and the nested source fails
- **THEN** Macus keeps forwarding the confirmed native publication

#### Scenario: Multiple publication sources claim one Mac port

- **WHEN** distinct native and nested publications claim the same loopback port
- **THEN** Macus revokes the ambiguous listener and its sessions and reports the conflict
