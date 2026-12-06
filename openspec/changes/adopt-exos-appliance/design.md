# Design

## Context

The exOS appliance (upmaru/macus-appliance `nix/appliance.nix`) bakes its configuration and carries these units:

| Unit | Runs | Starts |
| --- | --- | --- |
| `tama-bootstrap.service` | `/usr/local/libexec/tama-bootstrap.sh` | Every boot after `cloud-final.service`, when the script exists |
| `tama-storage.service` | `tama-storage.sh` / `tama-storage.sh stop` | When `/var/lib/tama-guest/enabled` exists, before Incus |
| `tama-bridge.service` | `tama-incus-guard.sh ensure`, then `tama-bridge.py` | When the marker exists, after storage and Incus |
| `incus.socket`, `incus.service`, `incus-startup.service` | NixOS Incus module | When the marker exists; nothing else starts them |

NixOS keeps unit files in the Nix store, so Macus cannot install units from its seed. The units belong to the image and the scripts to Macus.

## Decisions

### 1. Detect the init system, keep one payload

Each helper chooses `systemd` when `/run/systemd/system` exists (overridable with `TAMA_INIT` for tests), else `openrc`. One payload keeps one revision, one embedding and one set of observation strings. A second payload selected by image format was rejected because the two would drift.

### 2. The marker gates Incus

On first boot nothing may touch `/var/lib/incus` before storage mounts the pool's metadata dataset there. The bootstrap writes the marker after image verification and only then starts storage. A root whose image does not verify never enables Incus.

### 3. Verify the system closure by store path

Store paths are addressed by the hash of their inputs, so `readlink /run/current-system` equal to the record's `system_path` proves the booted closure. The guest no longer needs a package database to hash.

### 4. Host ID 0

ZFS on NixOS requires a host ID, and NixOS writes `/etc/hostid` at activation. The image sets `00000000`, which OpenZFS treats as no host ID, like an Alpine root without the file. The verifier accepts the file only as four zero bytes.

### 5. exOS seeds omit runcmd

`tama-bootstrap.service` already runs the helper on every boot. Running it from `runcmd` too would start two bootstraps at once on first boot.

### 6. Pin the public LTS image after qualification

Render the published exOS LTS catalog entry with the same format 2 identity used in draft qualification. Validate its measured archive and disk pins, Nix closure identity, locked inputs, exact Incus and ZFS versions, and build provenance. The catalog retains the prior Alpine LTS entry for exact-ID package lookup so an older state with only a creation journal still plans against its known source package. Starting an existing runtime continues to use its recorded root and data disks.

## Risks

- The unit and storage ordering has only fixture evidence until hardware acceptance.
- `incus admin waitready` replaces `incusd waitready` under systemd because the NixOS system path carries the client.
- A runtime moved from `stable` to `lts` would meet an Incus database from a newer release. A later change should refuse that downgrade.
