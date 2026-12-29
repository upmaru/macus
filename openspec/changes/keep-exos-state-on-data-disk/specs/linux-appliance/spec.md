# Spec Delta

## ADDED Requirements

### Requirement: exOS state on the data disk

The appliance SHALL keep the state of exOS, the state of each enabled provider and the checkpoint signing key in datasets of the owned pool, apart from the Incus database and the workload subtree. The storage layout SHALL stay readable for earlier roots.
- exOS and its providers SHALL run only while their own dataset is mounted. They MUST NOT fall back to the root disk.
- A failure of these datasets SHALL NOT stop storage, Incus, the bridge or a workload. A failure of one provider's dataset SHALL stop only that provider.
- On a new root nothing of exOS SHALL start before the Mac has delivered the exOS seed, which it does only when the runtime is ready.
- The datasets SHALL have room that workloads cannot take, and a limit so that they cannot take the room of workloads. Each provider SHALL have room that exOS and other providers cannot take.
- The appliance SHALL NOT destroy one of these datasets, also not when an image no longer has its provider.

#### Scenario: First start

- **WHEN** a new appliance has storage and Incus running and receives its first seed
- **THEN** the datasets and the key are created, and exOS and the providers start on them

#### Scenario: Existing pool without the datasets

- **WHEN** an upgraded root runs on a pool from an earlier image
- **THEN** the datasets are created in that pool, and the Incus database, the workloads and the layout marker are unchanged

#### Scenario: Earlier root on the same pool

- **WHEN** a root from before this change starts on a pool with these datasets
- **THEN** Incus and its workloads start, and the datasets are neither mounted nor changed

#### Scenario: Datasets not mounted

- **WHEN** the state step fails or is missing
- **THEN** exOS and the providers do not start, no file of theirs appears on the root disk, and Incus and the workloads run

#### Scenario: Workloads fill the pool

- **WHEN** workloads use all space that they can get
- **THEN** exOS can still write to its journal and a provider can still write an outcome

#### Scenario: Orderly stop

- **WHEN** the appliance stops while exOS and a provider run
- **THEN** they end before the pool is exported, and the export succeeds

#### Scenario: Legacy ext4 disk

- **WHEN** the data disk uses the legacy ext4 layout
- **THEN** Incus works as before, exOS does not start and health gives the reason `unsupported_storage`

### Requirement: Lost exOS state is reported

The appliance SHALL record in the pool which of these datasets it has created and the state version of each. The record SHALL be kept outside the exOS datasets, so that it remains when all of them are lost. A name SHALL NOT be removed from it. The appliance SHALL create a dataset only if the record does not name it. If a recorded dataset is missing, the record cannot be read, or a dataset has an unexpected mount point or owner, it SHALL refuse and change nothing. It SHALL raise a recorded version before exOS or a provider can use the dataset, and SHALL refuse if a recorded version is higher than the one of the image. A missing, foreign or empty data disk SHALL NOT lead to new exOS state for an existing root.

#### Scenario: Dataset is gone

- **WHEN** the record names the dataset of exOS and the pool does not have it
- **THEN** no dataset and no key is created, exOS stays off and health gives the reason `state_missing`

#### Scenario: All exOS datasets are gone

- **WHEN** the pool has its record but no dataset of exOS, its providers or the key any more
- **THEN** nothing is created, exOS stays off and health gives the reason `state_missing`, also if Macus has not pinned a key yet

#### Scenario: Older image on newer state

- **WHEN** the record has a higher version of exOS than the image
- **THEN** nothing is mounted for exOS or changed, exOS stays off and health gives the reason `state_newer`

#### Scenario: Interrupted creation

- **WHEN** the appliance stops after it created a dataset and before it recorded the name
- **THEN** the next start continues with that dataset and records it

#### Scenario: New provider

- **WHEN** an image enables a provider that the record does not name
- **THEN** only the dataset of that provider is created

#### Scenario: Empty disk in place of the data disk

- **WHEN** a root that owns a pool starts with an empty disk
- **THEN** storage is refused, and neither Incus nor exOS starts or creates anything

### Requirement: Access to the exOS state

Each of these datasets SHALL be readable only by the one service it belongs to, and the directory of the signing key only by root. The image SHALL give exOS and each provider a fixed numeric user ID, SHALL NOT use a number again for another name, and SHALL list the names, numbers and state versions of the image in `/etc/macus-exos-state`. That list SHALL have `exos`, `keys` for the directory of the signing key with the number of root, and each enabled provider, each exactly once. The storage step SHALL create and mount exactly these, and SHALL refuse the whole list if `exos` or `keys` is missing or a line has another name. The private key SHALL reach exOS only as a credential of its own service.

#### Scenario: Directory of the key

- **WHEN** the state step runs with a list that has `exos`, `keys` and one provider
- **THEN** the dataset `keys` is mounted at `/var/lib/tama-exos` for root only, before the key step runs

#### Scenario: List without the key directory

- **WHEN** the list has no line for `keys`
- **THEN** the step refuses before it changes anything, and exOS stays off

#### Scenario: New root with other users

- **WHEN** a new image adds a provider, and the pool holds state that an earlier root wrote
- **THEN** each file belongs to the same service as before, and no service can read the state of another one at any time

#### Scenario: Provider looks for the key

- **WHEN** a provider or exOS itself opens the key file by its path
- **THEN** the access is refused

#### Scenario: Unexpected owner

- **WHEN** the top directory of a dataset belongs to another number than the image names
- **THEN** its service does not start, and the owner of the files is not changed

### Requirement: Checkpoint signing key made by the appliance

Before exOS starts, the appliance SHALL make an ML-DSA-65 signing key if there is no key file, also when the journal has entries. The key SHALL be complete and tested before it gets its name, and the step SHALL NOT replace a file that exists. A key that cannot be read, has an unsafe owner or mode, or does not load SHALL be left as it is, and exOS SHALL NOT start. The private half SHALL NOT appear in health, logs, errors or a command line.

#### Scenario: No key yet

- **WHEN** exOS is about to start and there is no key file
- **THEN** the appliance makes one, and exOS signs its checkpoints with it

#### Scenario: Restart and upgrade

- **WHEN** the appliance restarts or gets a new root
- **THEN** the key file is unchanged and the same public key is reported

#### Scenario: Interrupted creation

- **WHEN** the appliance stops while the key is made
- **THEN** the next start finds either the complete key or none, and never a part of one

#### Scenario: Damaged key

- **WHEN** the key file exists and does not load, or reading it gives an error
- **THEN** the file is not changed, no other key is made, exOS stays off and health says `damaged`

### Requirement: exOS state in guest health

The guest helper SHALL report in the exOS part of its health whether the exOS state is ready, the reason if it is refused, the state versions of the image, the state versions in the record of the pool, each provider whose state was refused with its reason, and the raw public half of the signing key. It SHALL report the key only while the state is ready, and SHALL NOT read the private key. A problem with any of these SHALL NOT make the guest unhealthy.

#### Scenario: Ready

- **WHEN** the datasets are mounted and the key was checked in this boot
- **THEN** health has the state `ready`, both lists of versions and the public key

#### Scenario: Before the first seed

- **WHEN** a new root runs and has no seed
- **THEN** health already has the versions of the image, and nothing of exOS has started

#### Scenario: Refused for lack of space

- **WHEN** the pool has no room for the reserved space
- **THEN** health has the reason `no_space`, the runtime is ready, and Macus says how to free space or enlarge the disk
- **AND** exOS starts without a restart of the appliance after there is room

#### Scenario: One provider refused

- **WHEN** the state of one provider is refused and that of exOS and the key is ready
- **THEN** health has the state `ready` and names that provider with its reason
- **AND** exOS and the other providers keep running, and the helper does not restart them to try that provider again

#### Scenario: Image without this step

- **WHEN** the image is from before this change
- **THEN** the state is `absent` and no key is reported
