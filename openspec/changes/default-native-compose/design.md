# Design

## Context

Macus already has native Compose networks, volumes, image handoff and
container lifecycle operations. The explicit enrollment path generates a
fresh project name and saves its placement in the private Docker state. The
Containers library treats an unlisted Compose project as nested. Stock Compose
sends independent Docker API calls. Its network and volume creates can run
concurrently before container requests reveal ports, mounts, or other service
options. The server never sees the complete active Compose configuration.

The existing `docker-engine` change owns enrollment and bind policy.
`add-native-docker-published-ports` owns the Incus proxy and host relay used by
this change. Their requirements should be reconciled before the changes are
archived so the retired default and forwarding source cannot be restored by
archival order.

## Goals

- Run supported projects natively with the stock Docker Compose command.
- Keep an exact project name on one engine through requests and restarts.
- Use one localhost relay for eligible native standalone and Compose
  publications. Supersede the unpublished nested forwarding candidate.

## Decisions

### Make native placement a decision before the first mutation

Docker setup qualifies the native Compose environment. The first eligible
Compose-labeled create for a project with no recorded placement checks the
container, network, and volume inventories in both engines for its exact
project name. Use ownership labels and verified resource identities. Enable
automatic placement only when the installation is new or the upgrade has
established a fence for legacy creates. A local lock and an empty list alone
cannot prove that a timed-out request is absent from the daemon. An
unconfirmed upgrade keeps the existing explicit enrollment flow.

If nested resources already belong to the project, retain nested placement. If
only native resources belong to it, retain native placement. If both engines
are empty, choose native. If both have resources, or either inventory is
unconfirmed, return a Docker-shaped error without choosing an engine.

Reuse the existing Docker mutation lock and durable state write path. Persist
and publish the choice before sending the create to either engine. Use the
current lock owner to make that decision and keep it on the same request
deadline. The fresh-readiness path must not accept an older routing snapshot
after the write. Keep explicit enrollment compatible, and preserve placements
stored by older installations. Read-only requests, image operations, and
unlabeled standalone creates do not claim a Compose project.

Use a host-owned admission hook at the library's validated create boundary
for an exact Compose name with no saved placement. Leave library hosts
without this hook on their current routing policy. Use the same label parser
and deadline, and report errors from the host decision before dispatch.

Evaluate native support per mutation. A supported network or volume can be
created before a later unsupported service fails. Return the unsupported field
and preserve native placement. The user can run `docker compose down` to
clean up those resources. A later service cannot move the project to the
nested engine. This keeps regular Compose usable without adding a second
Compose parser or requiring a wrapper. A different project name also cannot
silently adopt a volume or network owned by the other engine.

### Qualify shared paths under Incus restrictions

Reuse Macus bind resolution and access modes. Translate only already exported
share roots under `/mnt/tama-shares/<name>`. Qualify Incus's restricted disk
path allowlist with exactly those roots and the existing managed volume pool
permissions. The project continues using isolated ID maps and the current
bridge ACLs. Verify the actual file reads and writes on exOS LTS, including
read-only shares, owner mapping, and source paths that escape a share. If
Incus path or ID-map restrictions block a supported mount, keep the share
case outside the cutover until it is resolved. Setup may change the Macus-owned
project policy and preserves the owner's configured Mac shares.
Treat native Compose qualification separately from nested engine readiness.
A share change that makes native Compose temporarily unavailable must leave
image and build operations available and preserve the existing placement.

### Reuse the native publisher for all Mac localhost ports

Use the existing Incus proxy lifecycle and Macus localhost relay. The initial
contract is fixed and Docker-assigned IPv4 TCP on Mac loopback. Verify that
native Compose publications appear in the same confirmed port inventory
as standalone OCI publications. Reuse allocation, conflict detection, and
listener and connection cleanup. Unsupported transport or host address
requests should report why the Mac cannot publish the port.

Projects already placed on nested Docker keep their resources and guest-side
bindings. Report the scope of nested mappings as guest-only. Document how to
identify affected projects and ports with the existing clients. Document recreating a project natively under a
fresh name, copying data only on the owner's instruction, and verifying the
new service before retiring the source. The example must cover a named volume
and a free destination port so the two projects can coexist during migration.
A project that stays nested must show that its mappings are guest-only.

Publish and pin the Containers changes used by the supported native path
before release. Qualify the shared relay without the nested exec forwarding
capability or engine image upgrade. Remove the nested publisher, its nested
port inventory and the release requirements used exclusively by that path.
Keep image and build APIs and any exec bridge features they use.

## Risks

- A placement write can succeed before a create times out. Keep the recorded
  engine on retry and let Compose re-query the project's resources.
- Compose cannot report unsupported options for every service before the
  first mutation. Use individual errors and verify `down` after partial
  deployment.
- Retained volumes can keep a project attached to the nested engine even
  after its containers disappear. Treat retained data as a migration case.
