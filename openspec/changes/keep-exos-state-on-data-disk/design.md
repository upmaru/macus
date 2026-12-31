# Design

**Status: accepted. The owner accepted the choices marked *Owner choice* by merging [the pull request that added this change](https://github.com/upmaru/macus/pull/172).**

The facts about other repositories are from upmaru/exos at [`cc6299f`](https://github.com/upmaru/exos/tree/cc6299f7d6a942cc35093171534ee4e95de10c69) and upmaru/macus-appliance at [`b5ee1e8`](https://github.com/upmaru/macus-appliance/tree/b5ee1e8b2807a91a8afc7b64132f79f20a474e43). They were read, not run.

## Context

| Fact | Where |
| --- | --- |
| exOS keeps its journal, with the executions and the policy, in `/var/lib/exos/exos.db`, and output that it has not imported yet in `/var/lib/exos/spool` | exOS `config/runtime.exs` |
| Each provider keeps `receipts.sqlite3`, which stops a step from running twice, and `outcomes.sqlite3`, which holds what exOS has not acknowledged yet, in `/var/lib/<provider>` | exOS `providers/sdk` |
| `exos.service` starts with every boot. It waits for no storage and not for the image check | exOS `nix/modules/exos.nix`, macus-appliance `nix/appliance.nix` |
| The image gives exOS neither a seed file nor a signing key, and does not enable the router | macus-appliance `nix/appliance.nix` |
| The data disk holds the pool `tama-data` with `metadata` (the Incus database) and `workloads`. Only `storage.sh` imports and mounts it | `Integration/guest/storage.sh` |
| An upgrade copies the data disk only if the Incus package changes | `add-runtime-upgrade`, decision 4 |
| Until an upgrade is committed, the daemon delivers no seed, because the runtime is not `ready` | `RuntimeService.deliverExosSeed` |

## Goals

- A runtime upgrade keeps the journal, its key and the state of the providers. A rollback brings back all of them from the same moment.
- A missing or damaged part is reported. It is never silently replaced by an empty one.
- Trouble with exOS never stops Incus or a workload.

## Decisions

### 1. Datasets in the existing pool

```text
tama-data
├── metadata            /var/lib/incus        (as today)
├── workloads           managed by Incus      (as today)
└── exos                not mounted; reservation and quota for all below
    ├── exos            /var/lib/exos         journal, policy, spool
    ├── keys            /var/lib/tama-exos    checkpoint.der
    └── exos-incus      /var/lib/exos-incus   one for each provider
```

The paths stay as exOS and its providers know them, so their services need no new setting. The datasets do not allow devices, set-user-ID files or programs.

The layout stays `zfs-v1`. An older root imports the pool, mounts `metadata` and leaves the rest alone. With a new layout name it would refuse the disk, and a rollback would be impossible.

**The image says which directories there are**, in `/etc/macus-exos-state`: one line for each with its name, numeric user ID and state version. The image build writes it from the enabled providers, so a new one cannot be forgotten. `storage.sh` accepts three kinds of names and builds the paths itself:

| Name | How often | Mounted at | Number |
| --- | --- | --- | --- |
| `exos` | Exactly once | `/var/lib/exos` | That of `exos` |
| `keys` | Exactly once | `/var/lib/tama-exos` | 0, for root |
| `exos-` and the ID of a provider | Once for each enabled provider | `/var/lib/` and the name | That of the provider |

It refuses the whole file, before it changes anything, if `exos` or `keys` is missing, a name appears twice, or a line has any other name or number.

When a later image has no longer some provider, its dataset stays and is not mounted, and its name and version stay on record (decisions 3 and 8). Macus never destroys one of these datasets. Only a confirmed runtime reset does, together with the whole disk.

**Alternatives considered:**
- *Directories in `metadata`.* Rejected: they would lie inside the directory of Incus, share its reserved 1 GiB, and a full journal could stop Incus.
- *One dataset for all.* Rejected: a provider that fills it would take the room in which the others write their outcomes.
- *A second data disk.* Rejected: upgrade, copy and rollback would have to keep two disks in step.

### 2. Its own start step, apart from the storage of Incus

The image gets a unit `tama-exos-state.service`. It runs `tama-storage.sh exos` after `tama-storage.service`. exOS, its providers and the key step require it. Incus and the bridge do not.

- The step creates what is missing and allowed to be created (decision 3), checks and mounts the datasets, and sets owner and mode.
- `exos.service`, the key step and each provider also carry `AssertPathIsMountPoint=` for their own directory. So they cannot run on the root disk even if the step has a mistake.
- If a directory on the root disk already has files where a dataset would be mounted, the step refuses and leaves both alone.
- When the appliance stops, systemd ends exOS and the providers before `tama-storage.service` exports the pool. The search for programs that keep the pool busy covers the new mounts too.
- After a refusal that can pass, such as too little space, the guest helper tries the step again every minute and starts exOS when it succeeds.

**Nothing of exOS starts before the Mac has sent the seed.** All these units have the condition that the seed file exists. It is on the root disk, holds only public values, and the Mac sends it again to each new root. The daemon does that only after an upgrade is committed. So an upgrade that fails and rolls back by itself has not touched the exOS state.

The cost: the upgrade does not test exOS before it commits. It never made exOS a condition of a healthy guest. A broken exOS shows afterwards, in status, and the owner goes back with `--rollback`.

### 3. Lost state is not made new

The pool remembers which datasets were created and which state version each of them has. This **record of the pool** is a ZFS property of `tama-data` itself, outside `tama-data/exos`. So it is still there when the exOS datasets are gone. A name is never removed from it.

| The step finds | What it does |
| --- | --- |
| No record and no `tama-data/exos`, on a new or on an existing pool | Creates the datasets. This is the first start with such an image |
| A provider that the record does not name | Creates its dataset, then adds the name |
| An empty dataset that the record does not name yet | Continues an interrupted creation |
| A dataset with files that the record does not name | Refuses with `state_unsafe` |
| A name in the record without its dataset, or a record without `tama-data/exos` | Refuses with `state_missing` and creates nothing |
| A record that it cannot read | Refuses with `state_unsafe` |
| A higher version in the record than in the image | Refuses with `state_newer` |
| A lower version in the record than in the image | Raises the version in the record, then goes on |
| A dataset with another mount point or owner than expected | Refuses with `state_unsafe` |
| A pool without a host and without a record | Records the host of the seed, then creates the datasets |
| A pool with another host than the seed | Refuses with `other_host` |
| A seed that is missing, damaged or names no valid host | Refuses with `mount_failed`, because it does not say whose disk this is |
| A record without a host, although there is a seed | Refuses with `state_unsafe` |

**The host** is a second property, `tama:exos-host`: the host ID of the seed with which the state was made. It is written before anything else, so a stop never leaves state without it, and it never changes. exOS ends its policy for good when its seed names another host. So exOS must not start on the data disk of another installation, also when that disk was exchanged under a root that has a seed already.

The record is written before a dataset is mounted for use, and so before exOS or a provider can change anything in it.

A problem with one provider stops only that provider. A problem with `exos`, `keys` or the record as a whole stops all of exOS.

### 4. Who may read what

| Directory | Owner and mode | Who reads it |
| --- | --- | --- |
| `/var/lib/exos` | `exos`, 0700 | exOS |
| `/var/lib/<provider>` | the provider's own user, 0700 | That provider. Not exOS and no other provider |
| `/var/lib/tama-exos` | `root`, 0700, and the key file 0400 | The key step. systemd hands exOS a copy with `LoadCredential=`. No provider gets one |
| `/run/tama-exos/checkpoint.pub` | `root`, 0644 | Everybody. It is the public half |

**The user IDs must be fixed.** NixOS chooses the IDs of `exos` and the providers when a root first starts, and remembers them on that root. A new image with one more user can choose differently. The files on the data disk carry only numbers. The journal could then belong to a provider, until systemd corrects it when exOS starts. So the image fixes one number for each name, never uses one again for another name, and lists them in its contract. The step refuses a dataset whose top directory belongs to another number.

**What this does not protect.** The data disk is a file of the owner on the Mac, and a backup of an upgrade is a copy of it. Both contain the signing key. No interface gives the key out, but a program that runs as the owner can read these files. Decision 18 first said that the key "never leaves the appliance", which was too strong. This change corrects it there. That decision already accepts that such a program can change the saved checkpoint. Also, the owner's own Incus access can mount any path of the guest into an instance. The operations that agents have today refuse a disk with a path of the host.

### 5. The signing key

A step of the exOS module, `exos-checkpoint-key.service`, runs after the datasets are mounted and before exOS. It uses exOS's own program, because the format is exOS's: the 54-byte form with the seed that Teals writes. It has no network and can write only to the key directory.

| It finds | What it does |
| --- | --- |
| No file | Makes a key in a temporary file, syncs it, loads it again and tests one signature. Then it gives the file its name in a way that fails if the name exists |
| A valid key | Nothing |
| Anything else: not readable, another size, mode or owner, a link, or bytes that do not load | Fails with `checkpoint_key_damaged` and leaves the file as it is |

After that it derives the public half from the private one and writes it to `/run`. It is made new at each start, so it cannot differ from the key.

"No file" means only that the system says that the name does not exist. A read error is never taken for a missing key.

As decision 18 says, a missing key is made also when the journal has entries. The server then reports `wrong_key`, unless it has no pin yet.

*Owner choice:* **with a damaged key exOS stays off**, and Macus says why. Decision 18 does not cover this case. It should almost never happen: the file is written once, completely, and ZFS checks each block. The way out is a rollback to a backup with a data copy, or a runtime reset. The alternative is a command that puts the damaged file aside and makes a new key, followed by `macus exos journal accept`. That is one more way to exchange the key, so it should come only if the case really occurs.

### 6. What health says

The helper adds to the `exos` part of its health:

- `state`: `ready`, `absent` (this image has no such step, or no seed has arrived) or `refused` with a reason: `unsupported_storage`, `no_space`, `state_missing`, `state_unsafe`, `state_newer`, `root_state_present`, `mount_failed`, `other_host`;
- `image_versions`: the names and versions from `/etc/macus-exos-state`, from the start and also without a seed;
- `state_versions`: the names and versions in the record of the pool, once the step has read it. Providers that the image no longer has are in it too;
- `refused_providers`: the name of each provider of this image whose own state was refused, with one of the reasons above. The field is missing if there is none;
- `checkpoint_key`: `present` with the raw public key in base64url, `absent` or `damaged`.

The key appears only while `state` is `ready`. The helper never opens the private file. None of this decides whether the guest is healthy.

A provider that was refused alone is not tried again every minute, also not after `no_space`: that would restart an exOS that works. The step checks it again when the appliance starts or a new seed arrives.

Macus turns each reason into a sentence in the exOS part of `macus runtime status` and in `macus doctor`, with what the owner can do.

### 7. How it behaves

| Case | What happens |
| --- | --- |
| **First start** | Storage and Incus start as today. The Mac records the versions and sends the seed. The datasets and the key are made, then exOS starts with an empty journal. The server pins the key and saves its first checkpoint (task 2.22) |
| **First upgrade to such an image** | The same, on the existing pool. What exOS wrote on the old root stays in the backup of that root. It is not moved |
| **Later upgrade** | The new root finds the datasets, the same key and the same numbers. The journal goes on, and the next check is `verified` |
| **Upgrade that fails before its commit** | exOS never started on the new root. The old root continues with the same state |
| **Rollback without a data copy** | Only the root goes back. Journal, key and provider state stay as they are, and the check is `verified` |
| **Rollback with the data copy** | The whole disk goes back to one moment, so exOS, the providers, Incus and the workloads fit together. The journal is older than the saved checkpoint: `rolled_back`, until the owner accepts it. The key is the same. If the copy is from before the first key, another one is made and the result is `wrong_key` |
| **Rollback to an image from before this change** | That root ignores the datasets. They are there again after the next upgrade. That image does not run the router, so Macus reports exOS as unavailable |
| **The Mac stops between the record and the seed, or before exOS has converted its state** | The record already has the new versions. A rollback uses the data copy, although the old state may still be there. That is the safe side |
| **The exOS datasets are gone, the pool is not** | `state_missing`. The record of the pool still names them, so there is no empty journal and no new key |
| **Workloads fill the pool** | exOS and the providers still have their reserved room |
| **exOS reaches its limit** | exOS removes old sealed content and then refuses new work with `storage_low`. Reads still work. Incus is not affected |
| **A provider cannot write an outcome** | It counts the loss and reports a gap when it can write again. Routed changes are refused with `storage_low` once exOS task 2.8 is built |
| **No room to create the datasets** | `no_space`. exOS stays off, and the text names the way to free space or to enlarge the data disk |
| **The Mac's disk is full** | The guest sees write errors on the whole data disk, as today. exOS cannot write its journal and admits nothing |
| **The data disk file is missing** | The daemon refuses to start the runtime, as today. Nothing is created |
| **Another or an empty disk in its place** | `storage.sh` refuses it, as today, because the root knows the ID of its pool. Neither Incus nor exOS starts |
| **A part of the disk is damaged** | ZFS reports a read error instead of wrong bytes. If the pool cannot be imported at all, neither Incus nor exOS starts, as today. A journal that cannot be read or whose chain is broken keeps exOS off, and the file stays. The other datasets still work |
| **Power loss** | The pool is consistent. exOS and the providers write to disk before they answer. A key or dataset that was half made is finished at the next start |
| **Runtime reset** | The disks are gone, as the command says. Backups stay. The server still has its pin and checkpoint, so the new key gives `wrong_key`. The reset says so and names `macus exos journal accept` (task 2.22) |

*Owner choice:* **reserve 2 GiB for exOS and its providers, and limit them to 8 GiB.** exOS keeps up to 1 GiB of sealed content and refuses work below 512 MiB free, so less than 2 GiB would not be enough. Workloads can then use 2 GiB less of the data disk (32 GiB by default). Within that, each provider has 64 MiB of its own for receipts and outcomes. The limit matters because no entry of the journal is removed yet, and how fast it grows has not been measured (task 5.3). Both values are set at each start, so a later version can change them.

*Owner choice:* **no exOS on old ext4 data disks.** Such a runtime works as before, but it has no datasets, and upgrade refuses it already. exOS reports `unsupported_storage`. These owners need a new runtime before agents can go through exOS. The alternative is a second way to store the state, with no reserved room, only for them.

### 8. The version of the state

An image can bring a newer exOS that converts its database at the first start. Today Macus would call that upgrade reversible if Incus is the same, and would make no copy. After a rollback the older exOS would open the converted database. exOS [allows that on purpose today](https://github.com/upmaru/exos/blob/cc6299f7d6a942cc35093171534ee4e95de10c69/lib/exos/repo.ex). A provider refuses its files instead, and [cannot convert older ones either](https://github.com/upmaru/exos/blob/cc6299f7d6a942cc35093171534ee4e95de10c69/providers/sdk/lib/exos/provider/database.ex).

So exOS, the key file and each provider get a state version: a whole number that rises whenever a database changes. The catalog names the versions of an image. The daemon keeps a **record of the Mac** with the versions of the state. It belongs to the data disk, is in the record that has the ID of the pool, and does not go back with the root.

**The record is written before exOS may touch the state, never after.** A version that the guest reports later would be too late: exOS may have converted its database, and the Mac stops before it hears of it. A rollback would then put an older exOS on newer data. So the order is fixed:

1. On a new root nothing of exOS starts without the seed (decision 2).
2. Before the daemon sends a seed, it compares the versions that the image reports with those in the catalog. If they differ, it sends no seed.
3. It then raises the record of the Mac to the versions of the image, and syncs it to disk. If that fails, it sends no seed.
4. Only then does it send the seed.
5. In the guest, the storage step raises the record of the pool before it mounts anything for use (decision 3).

So each record says "this version *may* have changed the data". It can be too high, and then a rollback uses a data copy that it did not need. It cannot be too low. If the two differ, the daemon takes the higher version for each name.

The record of the pool is the second guard, and it goes wherever the data goes. If a root with older versions ever meets newer data, its storage step refuses with `state_newer` and nothing of exOS starts.

**A version only rises, and a name stays.** When an upgrade drops a provider, its dataset stays, and so do its name and version in both records. A later rollback finds them there. Only a restored data copy brings back earlier records: a backup keeps the record of the Mac that belongs to its copy, and both return in one step of the rollback journal.

For each name that both the data disk and the new image have:

| New image | Upgrade |
| --- | --- |
| The same version | No effect on the class |
| A higher version | Migrating: the data disk is copied before the new root starts |
| A lower version | Refused, before anything stops |

A name that only one of them has changes nothing. This is the only exception to the rule of `add-runtime-upgrade` that an unchanged Incus package means no copy, and this change corrects that requirement too.

A record of the Mac that cannot be read counts as unknown. So does one that was lost and is written again for a data disk that is not new: it must not look like "no exOS state yet". The table does not apply then, and the upgrade is migrating, whatever versions the new image has. The list below says what an unknown record means for a rollback. The daemon marks it as unknown on disk before it sends a seed. It is known again when the guest has reported the record of the pool. A record that an earlier Macus wrote has no versions, and that is right, because that Macus never sent a seed to such an image.

How the host does this:

- The build report, the catalog and draft pins have the versions in the optional field `exos_state_versions`, for example `{"exos": 1, "keys": 1, "exos-incus": 1}`. It has `exos` and `keys`, and the names and numbers that `/etc/macus-exos-state` accepts. An image without exOS state has no such field.
- A root can be older than the installed Macus, whose catalog has only its own image. So Macus also writes the versions into the manifest from which it makes a root, and compares the running image with that one if its ID is not the one in the catalog. An image that reports versions which neither has gets no seed.
- A new data disk gets the file `runtime/data-disk-new`. The daemon removes it once the identity of the pool is recorded. While it is there, a missing record was never written. Without it, the record was lost and is unknown. A data disk from an earlier Macus that never had a record counts as unknown too, until the guest has reported the record of the pool.
- A record of another pool or of a later Macus is not replaced, and no seed is sent.
- `backup.json` has the versions of the image of its root, as the guest reported them. The record of the data copy is the `storage-identity.json` that each backup has already. If a rollback uses the copy of a later backup, it takes the record of that backup too.
- A root whose image has a list of versions that cannot be read fits only its own copy.
- No seed is sent while an upgrade, a rollback or another operation runs, because that operation may have read the record already.

A rollback restores only the root if the Incus package is the same and, for each name in the image of that root, the record of the Mac has the same version. Otherwise it needs a data copy that matches, by the rules that exist, or it is refused.

- A name that the record does not have is no obstacle: the record is written first, so there is no such state yet.
- A name that only the record has is no obstacle either: the old root leaves that dataset alone.
- For a root whose image has state versions, an unknown record never allows the root alone. A root from before this change follows the last point of this list.
- A backup's own copy always matches its root, also with an unknown record, because it was made after that root stopped. For a root whose image has state versions, the copy of a later backup needs a known record.
- An image from before this change has no versions and does not touch the datasets. It can get its root back alone, if the Incus package allows it.

*Owner choice:* **the copy covers the whole data disk.** On APFS it takes almost no time and at first no space. The cost comes with a rollback after a change of exOS alone: it also takes back what workloads wrote since the upgrade, and it asks for `--discard-data-since-upgrade` as today. The alternative is to put back only the exOS part. Workloads would keep their data, but the journal would then miss the requests that made instances which still exist, and Macus would have a second kind of rollback to test. A third way is no copy at all. After a rollback exOS would then stay off until the owner upgrades again.

**A guard in exOS itself.** It should refuse a database that a later version has converted. The record of the pool already stops most of these cases. This guard also works when somebody forgot to raise a state version. It changes a [decision that exOS has made and tested](https://github.com/upmaru/exos/blob/cc6299f7d6a942cc35093171534ee4e95de10c69/openspec/changes/adopt-eventful-state-machines/design.md), so it has to be decided there.

### 9. Which repository does what

| Repository | Part |
| --- | --- |
| upmaru/exos | The key step, the state versions, conversion of provider files, the option for fixed user IDs, the refusal of newer state |
| upmaru/macus-appliance | The units and their order, the numbers, `/etc/macus-exos-state`, turning on seed, key and router, the versions in the build report, the check of the image in CI |
| upmaru/macus | `storage.sh`, the guest helper, the catalog field, upgrade and rollback, the texts, the hardware test |

**Tasks that would follow in upmaru/exos.** They are proposals until that repository has them.

| ID | Task | Verification |
| --- | --- | --- |
| X1 | Add the key step to `nix/modules/exos.nix`, as an option, with the program that makes, checks and publishes the key (decision 5) | Tests for each row of the table, a stop after each step, two starts at once, and a search of output and logs for the key. The NixOS service test restarts exOS and gets a checkpoint with the same key |
| X2 | Give exOS, the key file and each provider package a state version that the Nix build can read | A test that fails if a migration or a schema changes and the version does not |
| X3 | Convert the files of the provider SDK from each released version to the next, in one transaction. Today another version stops the provider | A test with files of the earlier version: receipts, outcomes and their numbering are kept. A stop in the middle leaves the earlier version |
| X4 | Refuse a database that a later exOS has converted, before any change. This reverses part of task 1.3 of `adopt-eventful-state-machines` | The present test "is not refused" becomes a refusal, with an unchanged file |
| X5 | Add a user ID option to `services.exos.providers.<id>`. The module refuses a second definition of the user, so the image cannot set the number from outside | The provider test in CI checks the numbers and that two providers cannot have the same one |
| X6 | Keep staged uploads apart from receipts and outcomes, with a limit of their own. They do not have to survive an upgrade. Needed before stage 2, where Docker sends large ones | A test that a full upload area still lets an outcome be written |

X1, X2 and X5 are needed for the image. X4 is needed before the first release that real state depends on, because the older version is the one that refuses. A check that comes one release later cannot protect a host that goes back to the first. X3 is needed before the first release that changes a schema while real state exists.

**Tasks that would follow in upmaru/macus-appliance.**

| ID | Task | Verification |
| --- | --- | --- |
| A1 | Add `tama-exos-state.service`, the conditions, the order, the mount assertions and one target for all of exOS. Turn on the seed file, the key and the router, which the image does not have today. Document them in the image contract | A2 and A3 |
| A2 | Check the image in CI without starting it: `/etc/macus-exos-state` has `exos`, `keys` with the number 0, and one line for every unit with a state directory named `exos-*`, each with a fixed number and the version of its package. Each of these units, and the key step for `/var/lib/tama-exos`, requires the state step, and has the assertion for its directory. Incus and the bridge do not require it. The build report has the versions. No key is in the image | The CI job fails for a fixture with one of these missing |
| A3 | Start the units in a NixOS test in CI (on x86-64, as exOS does for its own), with a second disk, real ZFS and the guest scripts of a pinned Macus commit: first start, restart, a second root with other users on the same disk, a full pool, a missing dataset, a missing `tama-data/exos`, a root with lower versions and a stop with export | The test itself. It covers what the shell fixtures of Macus only imitate |

Order: Macus 1.x and 2.x can come first, because no image calls them yet. Then X1, X2 and X5, then A1 to A3, then a new image, its entry in the catalog and the hardware test.

### 10. What the providers need

- **Must survive:** receipts and outcomes. Without the receipts exOS has to treat open steps as unknown. Without the outcomes the journal misses results. Both are in the provider's directory and covered by decisions 1 to 4 and by X3.
- **Must stay together with exOS.** exOS acknowledges outcomes by their number, and a lost file starts again at 1. All of them are on one disk and go back together.
- **Does not have to survive:** staged uploads and crash dumps.
- **The client certificate of `exos-incus`.** Incus remembers it on the data disk. If its key were on the root, each upgrade would break the access and leave an old entry in the trust store. So it belongs into `/var/lib/tama-exos`, for root only. [`add-exos-incus-certificate`](../add-exos-incus-certificate/design.md) plans who makes it and what it may do.

## Risks

- **Two repositories have to be right together.** The image has the units and Macus the scripts. A missing part must end in "exOS off", never in state on the root disk. Task A3 tests the real pair.
- **Growth of the journal is unknown.** At the limit agents stop. Task 5.3 measures it before the switch.
- **exOS is not tested before an upgrade commits.** Accepted in decision 2.
- **A rollback after a change of exOS alone costs workload data.** The owner decides in decision 8. The upgrade says it before it stops anything.
