# Spec Delta

## MODIFIED Requirements

### Requirement: Network defaults

Guest and Incus workloads SHALL have outbound connectivity through host NAT and an Incus managed bridge. Privileged management MUST NOT be exposed on the LAN. Workload names and direct reachability from macOS SHALL be the opt-in `container-dns` capability, off by default. Forwarding published ports to macOS `localhost` SHALL remain a future capability.

#### Scenario: Outbound access

- **WHEN** a workload connects to the internet
- **THEN** traffic passes through the Incus bridge and Apple NAT

#### Scenario: Default runtime

- **WHEN** a runtime starts and container DNS has never been enabled
- **THEN** no resolver file, host route or name server listener exists on the Mac
