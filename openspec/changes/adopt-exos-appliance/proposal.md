# Proposal

## Why

Zack decided (2026-12-05) to move the appliance guest from Alpine Linux to [exOS](https://github.com/upmaru/exos), the NixOS-based operating environment, in two channels: `lts` (Linux 6.18, ZFS 2.4.4, Incus 7.0 LTS) and `stable` (Linux 7.3, ZFS 2.4.5, Incus 7.7). upmaru/macus-appliance builds those images (change `add-exos-appliance-image`) with image record format 2 and guest unit contract v1. Macus must recognise them, verify them at first boot and run its guest helpers under systemd before any exOS image can be qualified on hardware.

## What Changes

- **Guest helpers run under OpenRC or systemd.** `bootstrap.sh`, `storage.sh` and `incus-guard.sh` detect systemd (`/run/systemd/system`). On exOS the bootstrap skips everything the image bakes (DHCP client, sysctl, cgroup mode, subordinate IDs, `incusd` options, service registration), writes `/var/lib/tama-guest/enabled` only after it verifies the image, then starts `tama-storage.service`, Incus through the guard and `tama-bridge.service`. The helpers retain the existing `MACUS_OBSERVATION` and `TAMA_*` lines.
- **Bounded Incus restarts under systemd.** The guard reads `incus.service` state from systemd, restarts it with `systemctl`, clears a crash with `reset-failed`, waits with `incus admin waitready` and copies the unit's journal as crash evidence. The exOS image disables systemd's own restarts of `incus.service`.
- **Image record format 2.** `verify-appliance-image.sh` accepts format 2: the record must equal the seed's, the booted kernel must match, `/run/current-system` must be the recorded system store path, and `/etc/hostid` may exist only as host ID 0.
- **Draft qualification of exOS images.** Draft pins with `image_format: 2` name `nixos_release`, `system_path` and `closure_sha256`, and IDs of the form `exos-<NixOS release>-<channel>-<n>`. `PrebuiltImageIdentity` renders format 2 records.
- **No runcmd for exOS seeds.** The image starts `tama-bootstrap.service` on every boot after cloud-init, so an exOS seed omits `runcmd` and its diagnostics use `systemctl`.
- **Bridge health** reports the Incus package version from its Nix store path on exOS. The upgrade planner uses that version according to the `add-runtime-upgrade` change.

After hardware qualification and publication, pin exOS LTS as the sole image for new runtimes and as the target for explicit runtime upgrades. Retain the Alpine LTS catalog record for states created before the switch.

## Capabilities

### Modified Capabilities

- `linux-appliance`: exOS images, format 2 verification and systemd provisioning.

## Impact

- `Integration/guest/*`, the embedded payload and the catalog's payload revision, `DraftQualification.swift`, `SeedPreparation.swift` and tests.
- Existing Alpine appliances keep their behaviour; the payload revision changes as with any helper change.
- Hardware acceptance on Apple Silicon is still required for both exOS channels, including an Alpine-to-exOS runtime upgrade that adopts the existing pool.
