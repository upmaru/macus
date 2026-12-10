# Docker published ports

## ADDED Requirements

### Requirement: Incus-backed Mac localhost publication

On a qualified release after cutover, Macus SHALL publish confirmed native
Compose and standalone IPv4 TCP mappings through Incus proxy devices and the
Mac loopback relay. Macus SHALL preserve the assigned port across a workload
restart and release its listener when the publication ends. Macus SHALL
surface a host port collision or unsupported binding. Nested mappings SHALL
be visible as guest-only after the nested forwarding source is retired.

#### Scenario: Native Compose publishes a database

- **WHEN** a running native Compose service has a confirmed fixed or Docker-assigned IPv4 TCP publication and Mac forwarding is enabled
- **THEN** its Incus proxy device is reachable on the same port on macOS loopback
- **AND** removing the publication releases the Mac listener

#### Scenario: Existing Mac port owner

- **WHEN** a process already owns the requested macOS port
- **THEN** Macus reports the conflict and leaves the incumbent listener in place

#### Scenario: Existing nested published port

- **WHEN** a legacy nested project publishes a guest port after cutover
- **THEN** Macus reports the mapping as guest-only and opens no Mac listener
