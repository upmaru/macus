## Why

Macus runs Docker workloads inside an exOS VM. Mac applications need an
owner-controlled loopback endpoint for published ports.

## What Changes

- Persist the owner-local choice to mirror supported IPv4 TCP publications.
- Reconcile macOS loopback listeners against exact, active Incus proxy devices.
- Report unsupported publications and host port collisions through Docker
  status and doctor. Keep nested Docker publications in the guest.

## Capabilities

### New Capabilities

- `docker-published-ports` defines the shared host listener and TCP relay.

## Impact

The Macus gateway owns listeners and uses the private guest loopback relay.
The native publishing and default native Compose changes define eligible
workloads. Docker API traffic and the nested image store use their existing
transport.
