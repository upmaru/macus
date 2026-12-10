# Proposal

## Why

Macus already runs enrolled Compose projects as native Incus OCI instances.
An ordinary `docker compose up` still selects nested Docker for new projects,
leaving two ways to publish ports to the Mac.

## What Changes

- Select native placement automatically for a new Compose project on a qualified
  exOS LTS installation. Keep one durable placement across its container,
  network, and volume operations.
- Keep existing projects with their original engine. Report unsupported
  requests in native projects with the feature that prevents the operation.
- Use Incus proxy devices and the Macus localhost relay for native publications.
  Qualify a Compose project with a locally built image, a named volume, and a
  bind mount from an existing Macus share.
- Supersede the unpublished nested macOS forwarding candidate. Verify the
  native path and document how to migrate an existing project. Existing projects that stay nested retain their
  guest-side port mappings.

## Capabilities

### New Capabilities

### Modified Capabilities

- `docker-engine` changes the default placement of new Compose projects and
  preserves the placement of existing resources.
- `docker-published-ports` makes Incus proxy devices the source of Macus
  localhost publications after cutover.

## Impact

Macus setup, Docker request admission, persisted placement, status, and doctor
change. The Containers library supplies the trusted placement and inventory
contract. Macus keeps the existing Incus proxy lifecycle and exOS relay.
Image builds and storage stay in the nested engine.
