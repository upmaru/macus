## Context

`127.0.0.1` in macOS and in the exOS appliance are separate endpoints.
An Incus proxy device publishes an eligible native Docker workload in exOS.
The Macus gateway exposes the same port on macOS IPv4 loopback when the
local owner enables forwarding.

## Decisions

### Store a local owner preference

The owner-local Docker setup request updates the preference. The ordinary
Docker credential cannot enable forwarding. On disable, close the listeners
and existing relays. This leaves workloads and guest port mappings available.

### Reconcile verified publications

Use the active Incus-backed publication inventory. Periodic reads repair
missed lifecycle notifications. Bind `127.0.0.1` exclusively and preserve
other listeners when an individual bind reports a collision. Close sessions
when the exact workload or device is no longer confirmed. Ignore obsolete
inventory responses after a reset. For each accepted connection, recheck the
claim before and after connecting to the guest loopback relay.

### Use one bounded byte relay

Use the owner-private `ports.sock` and flow-controlled vsock transport
defined in `add-native-docker-published-ports`. Bound concurrent connections,
queue sizes, and dial time. Propagate half-close in either direction. The
guest connects to the confirmed numeric port on its IPv4 loopback, where the
Incus proxy device delivers the connection to the native workload.

Nested Docker keeps its image store, build and guest-side publication
behavior. Its Docker event stream and exec helper are outside the Macus port
forwarding path. The earlier nested forwarding prototype is recorded in
`qualification.md`.
