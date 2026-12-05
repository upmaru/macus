# Tasks

## 1. Guest helpers

- [x] 1.1 Detect systemd in `bootstrap.sh`, `storage.sh` and `incus-guard.sh`; on exOS verify, write the enabled marker, then start storage, Incus and the bridge through systemd. Verify with fixtures that OpenRC behaviour is unchanged and that exOS never starts storage before verification.
- [x] 1.2 Verify image record format 2 (record, kernel, booted system path, host ID 0) with fixtures for each mismatch.
- [x] 1.3 Report the Incus version from the Nix store path in bridge health; verify with fixtures.
- [x] 1.4 Re-embed the payload and update the catalog's payload revision.

## 2. Host

- [x] 2.1 Render format 2 records in `PrebuiltImageIdentity` and accept `image_format: 2` draft pins; verify rejection of mixed or mismatched pins in Swift tests.
- [x] 2.2 Omit `runcmd` from exOS seeds and use systemd diagnostics; verify Alpine seeds are unchanged.
- [ ] 2.3 Run `Integration/scripts/check.sh` on macOS (CI).

## 3. Hardware acceptance (requires published or draft exOS images from macus-appliance)

- [ ] 3.1 On Apple Silicon with isolated state, qualify the `lts` and `stable` drafts: fresh ZFS and ext4 starts, restart, Incus crash recovery, a native OCI container and a nested-engine build.
- [ ] 3.2 Upgrade an Alpine LTS runtime to the exOS `lts` draft and confirm the pool is adopted without a forced import, then roll back.
- [ ] 3.3 Pin the qualified exOS image in the catalog in a separate change.
