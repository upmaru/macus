# Tasks

## 1. Exact Compose placement

- [x] 1.1 Reuse the existing enrollment inventory reads to classify an exact project as unused, native, nested, mixed, or unconfirmed. Cover stopped containers, retained volumes, owned bridges, pending claims, and malformed or partial replies.
- [ ] 1.2 Add the optional trusted host hook in the Containers create boundary and wire Macus to it under the existing mutation lock. Persist placement before creating resources, preserve explicit enrollment and request deadlines, and cover concurrent first creates, restart, and ambiguous state writes.
- [ ] 1.3 Qualify automatic placement on fresh exOS setup. Establish an upgrade fence for earlier nested mutations before enabling it on existing state. Verify stock Compose error and cleanup behavior when an unsupported service follows a successful network or volume create.

## 2. Native publishing and configured shares

- [ ] 2.1 Reuse the Incus proxy inventory and Mac localhost relay from `add-native-docker-published-ports`. Exercise supported and unsupported bindings, immutable ownership, fixed and allocated ports, reuse after restart, existing listener conflicts, and removal.
- [ ] 2.2 Qualify the restricted share-path policy on exOS LTS before enabling automatic placement with shares. Exercise bind mount reads and writes, UID and GID expectations, read-only enforcement, a missing source, symlink escape, and named volumes in the same project.
- [ ] 2.3 Publish and pin the Containers release carrying the placement and port inventory changes, then run the canonical Macus checks with only published dependencies.

## 3. Cutover

- [ ] 3.1 On authorized disposable exOS LTS state, use stock `docker compose up` without enrollment. Verify a locally built image runs natively, service DNS and bind mounts work, Postgres persists data in a named volume, and fixed and assigned ports reach Mac loopback through exact Incus proxy devices. Reboot, query the data again, and verify `down` releases the listeners with OrbStack untouched.
- [ ] 3.2 On a disposable legacy state, report nested projects and their affected Mac ports, then verify a migration with a retained data volume, a fresh native project name, and an unused host port. Document the steps and retain the old data until the native service is confirmed.
- [ ] 3.3 Once the native release and migration checks pass, remove the nested Mac forwarding source and its exclusive dependencies. Keep nested image builds and guest mappings, report the latter as guest-only, and validate the reconciled OpenSpec requirements and release checks.
