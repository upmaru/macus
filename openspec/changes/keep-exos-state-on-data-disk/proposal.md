# Proposal

## Why

The exOS image keeps the state of exOS on the root disk: its journal in `/var/lib/exos`, and the receipts and outcomes of each provider in `/var/lib/exos-*`. A runtime upgrade replaces the root disk. So each upgrade would delete the record of what agents did, and Macus would report it as an attack ([decision 18](../route-workloads-through-exos/design.md#18-checkpoints-of-the-journal) of `route-workloads-through-exos`).

That decision also needs a key with which exOS signs checkpoints of the journal. Nothing makes one today.

No agent uses exOS yet, so nothing has been lost. This has to work before the first one does.

## What Changes

- **One place on the data disk for everything that exOS must keep.** The journal, the state of each provider and the signing key get their own ZFS datasets in the pool `tama-data`, beside the Incus database and the workloads. They have reserved room and a limit.
- **exOS never runs on the root disk.** If its datasets are not mounted, exOS does not start and Macus says why. Incus and the workloads keep running.
- **The appliance makes the signing key** before exOS starts, if there is none, and never replaces one. The guest helper reports the public half in its health.
- **An upgrade also looks at the version of the exOS state.** If the new image would convert that state, Macus copies the data disk first, as it does for a new Incus. The new versions are recorded before the new exOS can start, so an older exOS never gets the converted state.
- **Fixed user IDs** for exOS and its providers, so that a new root cannot give the files of one to another.

The work is split over three repositories. This change holds the plan and the tasks for Macus. The [design](design.md#9-which-repository-does-what) names the tasks that upmaru/exos and upmaru/macus-appliance would get.

## Not in this change

- Reading and checking the journal, pinning the key and `macus exos journal accept`. That is task 2.22 of `route-workloads-through-exos`.
- The switch of agents, Docker or `/1.0` to exOS. Nothing here changes a path.
- Moving state from the root disk of today's appliances. exOS runs there without a seed, so no request was ever admitted.
- Who makes the client certificate with which `exos-incus` reaches Incus. The design only says where it has to be kept.

## Capabilities

### Modified Capabilities

- `linux-appliance`: where the exOS state is, who can read it, the signing key, and what health reports.
- `runtime-lifecycle`: the version of the exOS state in upgrade and rollback. Two requirements of the active change `add-runtime-upgrade` get this exception in their own text.

## Impact

- `Integration/guest/storage.sh`, `bridge.py`, the embedded payload and their fixture tests.
- The upgrade plan, the records beside the runtime disks, backups, and the texts of status, doctor, upgrade and reset.
- The appliance catalog gets the versions of the exOS state in the image.
- A new appliance image is needed. Today's `exos-26.05-lts-2` has none of the units.
