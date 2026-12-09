# Local ingress

## Purpose

Local ingress provides owner-managed HTTPS names for published Macus
workloads on macOS loopback while preserving the native TCP publishing path.

## ADDED Requirements

### Requirement: Optional exOS ingress service

Macus LTS appliances SHALL include the optional native Caddy systemd
service. It SHALL start only through owner opt-in and with verified
persistent storage. The guest SHALL store the local CA private key on that
volume with service-only access and make only the public certificate
available for macOS trust setup.

#### Scenario: Fresh disabled appliance

- **WHEN** a fresh exOS LTS appliance boots without owner opt-in
- **THEN** Caddy is inactive and Macus opens no HTTPS ingress listener

#### Scenario: Appliance replaces its root

- **WHEN** ingress restarts with the same persistent volume after a root image replacement
- **THEN** it uses the same local CA and applies the host's current routes

### Requirement: Owner-managed HTTPS routes

Owners SHALL explicitly select exact names beneath `macus.internal` and
confirmed native Incus proxy publications. Macus SHALL apply only these
routes through the private guest control channel and withdraw routes whose
publication is no longer confirmed. Caddy SHALL use its private admin
socket and terminate HTTPS on exOS loopback.

#### Scenario: Published web service

- **WHEN** an owner registers a name for a confirmed native HTTP publication
- **THEN** a trusted local HTTPS client on macOS can reach that service through the shared listener

#### Scenario: Borrowed name or endpoint

- **WHEN** a route duplicates an existing name or refers to an unverified publication
- **THEN** Macus refuses that route and leaves other confirmed routes available

### Requirement: Shared loopback listener

Macus SHALL reuse its loopback transport for ingress, with one unprivileged
IPv4 loopback listener on port 8444. Macus SHALL report conflicts and remove
ingress connections on disable or guest loss. Raw TCP publications SHALL
continue through their Incus proxy devices independently.

#### Scenario: An existing listener owns the port

- **WHEN** a Mac process already owns the ingress port
- **THEN** Macus reports the conflict without taking over that listener

#### Scenario: Disable ingress with raw TCP active

- **WHEN** the owner disables ingress while a raw published TCP session is open
- **THEN** the HTTPS listener and its sessions close while the raw session continues
