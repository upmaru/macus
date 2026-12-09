# Design

## Context

The native published-ports candidate has an owner-private Mac socket and a
vsock transport to an IPv4 loopback destination on exOS. Incus proxy devices
already publish the workload endpoints there. The container DNS design
reserves `macus.internal` and leaves HTTPS to this change. On the target Mac,
the owner can bind `127.0.0.1:8444` and receives `EACCES` on
`127.0.0.1:443`.

## Goals

- Serve explicitly registered web names through one optional Caddy process
  and one Mac loopback listener.
- Preserve Caddy's local CA through a guest OS image replacement.
- Keep raw workload TCP on the existing Incus proxy path.

## Decisions

### Native service and persistent storage

Export `exos.nixosModules.ingress` with an optional
`services.exos.ingress.enable` inclusion flag. The Macus appliance enables
inclusion for its LTS image and supplies the persistently mounted state root.
Use stock NixOS Caddy and a dedicated service account. The unit is absent from
automatic boot activation and starts on an owner-driven request.

The appliance keeps service data in a dedicated private subtree on the
verified persistent Incus volume. Bind only that subtree into the Caddy
service namespace. Start after storage is mounted, stop before storage
export, and fail startup if the expected mount is unavailable. Keep private
keys on the guest. Route configuration is authoritative on the Mac. Caddy
starts with an empty route set after a service restart and Macus reapplies
the current owner's routes.

### Explicit owner routes and a private control path

An owner-authenticated runtime operation configures ingress and returns
status. Owners register exact names beneath `macus.internal` and select a
native publication by immutable Docker container identity and TCP mapping.
Verify the publication against the active Incus proxy inventory. Withdraw
routes when the verified publication disappears or changes identity.
Reject duplicate names, conflicting DNS ownership and the ingress port as an
upstream. Start with bounded exact aliases and IPv4 TCP.

Caddy's admin API listens on a permissioned Unix socket at
`/run/exos-ingress/admin.sock`. A fixed, owner-private Mac Unix socket
`ingress.sock` reaches a host-CID-only guest control handler over vsock
8446. Use one 32-bit big-endian length-prefixed JSON request and response,
each up to 32 KiB. The guest accepts `status`, `apply`, `stop`, and
`ca`. Apply contains only exact hostname and loopback-port pairs. The guest
generates Caddy's configuration, and the CA operation returns only its
public root certificate. The control channel is separate from live HTTPS
connections and from the numeric Docker port handshake. macOS trust
installation remains an explicit owner action.

### Shared HTTPS transport

Bind both HTTPS endpoints to IPv4 loopback port 8444 for the first release.
Keep TLS end to end between the local client and Caddy. Use the existing
Macus loopback data relay and its flow control. Keep HTTP redirects and
HTTP/3 disabled for this TCP-only publication. Report conflicts without
taking over any existing listener. The ingress listener has its own
generation and closes its sessions on disable, guest loss, or a route
withdrawal. Ingress enablement is independent of raw forwarding.

The host resolver can map registered ingress aliases to `127.0.0.1` when
the separate container DNS capability is available. Until that integration
ships, test named HTTPS with an explicit host-to-loopback override and the
exported CA. A default-port URL needs a separate privileged bind design on
this Mac.

## Risks

- Guest loopback is also used by Incus proxy devices. Treat a bound service
  port as exclusive, verify Caddy's applied generation before advertising
  ingress and reject conflicts through the existing socket ownership rules.
- Replacing appliance root storage can change the local CA if a unit starts
  before data is mounted. Fail closed and verify CA continuity across root
  replacement.
- An unqualified or older guest can lack the control endpoint. Report ingress
  unavailable and preserve the rest of the runtime.
