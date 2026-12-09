## Context

Native Compose already creates Incus-managed proxies. A host-bound Incus device belongs to the exOS VM, so its explicit loopback binding is a different endpoint from the loopback inside nested dockerd. The existing macOS listener owner and its nested relay are the basis for this extension.

## Decisions

### Use the qualified native project and existing port lifecycle

Give the Containers SDK an explicit standalone publication capability, independent of Compose network enrollment. Preserve the existing pure eligibility defaults for hosts that do not supply it. Macus qualifies a native project using its owned, restricted configuration, exact proxy permission and the default registry. An existing unrestricted project can be migrated only through the established empty-project guard. A project that cannot safely qualify retains legacy placement.

Use the existing verified native port plan, exact Incus proxy devices and allocation lifecycle. Standalone fixed and Docker-assigned IPv4 TCP publications qualify when the rest of the request qualifies. Existing Compose behavior and the placement of existing workloads stay intact. Macus keeps build and image operations on the nested engine.

### Reuse one host listener registry

Observe native claims through the native container inventory and confirmed installed proxy device records. A lifecycle notification wakes the same reconciler, and periodic reads repair missed events. Bind each active supported claim only on macOS IPv4 loopback using the existing owner preference. Preserve each healthy source through a transient failure of the other source, and release the failed source's sockets and sessions. A distinct native or nested owner claiming the same Mac port is ambiguous. The listener registry releases that port and reports the conflict.

Fence accepts with the immutable workload identity and exact publication. Re-observe the claim before and after dialing. An absent, changed or mismatched proxy device cannot authorize a relay. Native publication observation and guest dial do not depend on the nested engine's optional TCP bridge capability.

### Use a private host-to-guest loopback transport

Retain the Incus proxy's original listen address and let it handle host-to-container delivery inside exOS. Swift owns an owner-private `ports.sock` in the state directory and opens one host-CID-only vsock connection on the guest bridge's dedicated port. The startup message is one unsigned big-endian 16-bit port. Port zero probes readiness and returns the acknowledgement without opening TCP or starting framing. For published ports, the guest connects only to IPv4 `127.0.0.1`, acknowledges a successful connect with one zero byte, then uses the existing bounded DATA/CREDIT/END framing in both directions. The Macus listener sends the port from the verified device, applies existing session limits, and closes stale relays. The private path exports no arbitrary destination address or public API.

The host-delivered guest bridge can run on the existing exOS LTS image. A guest without the new relay keeps its existing Incus and health paths. Native forwarding reports unavailable until the guest transport is ready.

## Risks and operational limits

The change must preserve native device ownership and half-close, backpressure, isolation and revocation behavior on the VM transport. The acceptance runs both an explicit loopback bind and an ordinary published port where practical, and never displaces another process on the Mac.
