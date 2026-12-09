## Why

A standalone Docker create with a supported TCP publication currently falls back to nested dockerd. Macus can keep the workload native by translating the publication into an Incus proxy device, then make the resulting guest listener reachable from macOS loopback.

## What Changes

- Keep eligible standalone Docker IPv4 TCP publications on the native Incus OCI path in a qualified Macus workload project.
- Reuse the native Compose proxy device allocation and lifecycle for guest publications.
- Include verified native publications in the existing opt-in host listener registry and report conflicts with the existing nested source.
- Connect to the Incus proxy inside exOS through a private, flow-controlled vsock relay.
- Verify native Postgres, its actual Incus proxy device and a macOS SQL connection on an isolated exOS LTS VM.

## Capabilities

### Modified Capabilities

- `docker-published-ports` adds native standalone placement and loopback forwarding.

## Impact

Macus, the released `opsmaru_containers` SDK, and the host-delivered exOS guest bridge change together. The optional app uses the existing Docker status surface. Existing workloads preserve their placement. Automatic DNS, direct bridge routing and Mac-side UDP are outside this change.
