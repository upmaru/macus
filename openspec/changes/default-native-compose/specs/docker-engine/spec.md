# Docker engine

## ADDED Requirements

### Requirement: Automatic native Compose placement

Macus SHALL select native Incus OCI placement for a new Compose project on
a qualified exOS LTS installation before creating its first supported
container, network, or volume. Macus SHALL persist the exact project name and
one engine choice before a create reaches the selected engine. Existing
placements and resources SHALL keep their engine. An unconfirmed inventory,
mixed ownership, or unavailable native target SHALL return a Docker-shaped
error before a create that depends on that decision. Image and build
operations SHALL use the nested engine.

#### Scenario: Upgrade with an uncertain earlier create

- **WHEN** Macus cannot establish that earlier nested mutations have finished
- **THEN** Macus preserves explicit enrollment and leaves automatic placement disabled

#### Scenario: Concurrent creates for a fresh project

- **WHEN** stock Compose concurrently creates a network and a volume for a qualified project name unused by either engine
- **THEN** both resources are native, and later creates and retries for the project use the saved placement

#### Scenario: Retained nested data

- **WHEN** the project has an existing nested volume and no running containers
- **THEN** the volume and subsequent creates retain nested placement

#### Scenario: Unsupported service after a supported resource

- **WHEN** a native project's network exists and a later container create contains an unsupported option
- **THEN** Macus names the unsupported option, retains native placement, and allows Compose to remove the existing network

#### Scenario: Unconfirmed placement

- **WHEN** Macus cannot confirm both resource inventories for an unplaced project
- **THEN** the request reports that placement is unavailable and creates no workload resources

### Requirement: Native Compose configured shares

Macus SHALL honor existing Macus share access modes for supported native
Compose bind mounts. A source SHALL resolve inside a configured Macus share
and remain within that share when Incus mounts it. Project qualification
SHALL preserve its isolated identity and network ACLs.

#### Scenario: Existing source tree

- **WHEN** a native Compose service binds a directory inside a configured share
- **THEN** the service sees the shared files with the configured access mode

#### Scenario: Escaping bind source

- **WHEN** the requested bind resolves outside its configured share
- **THEN** Macus refuses the mount before the container starts
