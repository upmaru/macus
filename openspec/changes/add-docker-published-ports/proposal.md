# Proposal

## Why

Docker publishes ports inside the nested engine, so a macOS client cannot reach a service such as tama-dev Postgres at `127.0.0.1:55432`. Local clients need the same fixed address and port when switching their Docker context from OrbStack to Macus.

## What Changes

- Add owner-enabled forwarding for active IPv4 TCP publications reported by the managed nested Docker engine, including fixed ports and the actual ports Docker allocates for dynamic mappings.
- Bind mirrored ports on macOS IPv4 loopback. An unspecified or wildcard Docker host address maps to Mac loopback as well. Report unsupported host addresses, IPv6 and UDP without opening listeners for them.
- Reconcile listeners from engine state after startup, container changes and event-stream reconnects. Report collisions and unavailable upstreams through Docker status and doctor. Keep Docker's own publish response and container state authoritative.
- Qualify the first delivery with a Postgres query at `127.0.0.1:55432` on isolated exOS state and with an occupied-port test that leaves the incumbent process serving traffic.

## Capabilities

### New Capabilities

- `docker-published-ports` provides owner-enabled, loopback-only access from macOS to published nested Docker TCP ports.

### Modified Capabilities

## Impact

- Macus Docker supervisor, local listeners and read-only status, plus the Docker CLI setup and doctor surfaces from `add-docker-engine`.
- Depends on a measured nested engine artifact. The data-path spike qualifies an extension to the existing Incus exec bridge before production code adopts it.
- Native OCI and its future Compose port support continue to use their own Incus-backed publication contract. This proposal delivers the Mac-to-nested-engine hop first.
