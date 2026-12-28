# Spec Delta

## ADDED Requirements

### Requirement: Version of the exOS state in upgrades

Upgrade SHALL also compare the versions of the exOS state, in addition to the Incus package. The catalog SHALL name the state version of exOS, the signing key and each provider in an image. The host SHALL keep a record of the state versions of the data disk, beside the identity of the pool and not with the root. For each name that both sides have, a higher version in the target SHALL make the upgrade migrating even if the Incus package is equal, and a lower one SHALL refuse the upgrade before the runtime is stopped. A name that only one side has SHALL NOT change the class. A record that cannot be read or is unknown SHALL make the upgrade migrating. The plan SHALL say that the exOS state is the reason for the copy.

#### Scenario: Same versions

- **WHEN** the Incus package and all state versions are equal
- **THEN** the data disk is not copied

#### Scenario: Newer exOS state

- **WHEN** the target has the same Incus package and a higher state version of exOS or of one provider
- **THEN** the data disk is copied before the new root first boots, and the plan names the reason

#### Scenario: Older exOS state

- **WHEN** the target has a lower state version than the data disk
- **THEN** the upgrade is refused and nothing is changed

#### Scenario: First image with exOS state

- **WHEN** the data disk has no recorded state version
- **THEN** the exOS state does not change the class

#### Scenario: Old root in between

- **WHEN** the owner went back to an image without state versions and upgrades again to one with a higher version than the data disk has
- **THEN** the upgrade is migrating, because the versions were recorded with the data disk

### Requirement: State versions recorded before exOS runs

The host SHALL raise its record to the state versions of the running image, durably, before it sends an exOS seed to that image. It SHALL NOT send a seed if the record cannot be written, or if the versions that the image reports differ from its catalog entry. It MUST NOT depend on a report that the guest makes after exOS has started. When it later learns of a higher version from the pool, it SHALL take the higher one. A recorded version SHALL only rise and a name SHALL stay, also when an image no longer has that provider. Only the restore of a data copy SHALL bring back an earlier record, the one that belongs to that copy, and a runtime reset SHALL delete it. A record that is unreadable, or that was lost for a data disk that is not new, SHALL be marked as unknown before a seed is sent, and SHALL stay unknown until the guest has reported the record of the pool.

#### Scenario: Stop after the state was converted

- **WHEN** an upgrade raised a state version, the new exOS has converted its database, and the daemon stopped before any later health arrived
- **THEN** the record already has the higher version, and a rollback uses the data copy or is refused

#### Scenario: Stop before the seed

- **WHEN** the daemon stops after it has written the record and before it has sent the seed
- **THEN** a rollback uses the data copy or is refused, although exOS has not started

#### Scenario: Record cannot be written

- **WHEN** the record cannot be written or synced
- **THEN** no seed is sent, nothing of exOS starts on the new root, and Macus gives the reason

#### Scenario: Image differs from the catalog

- **WHEN** the running image reports other state versions than its catalog entry
- **THEN** no seed is sent and the record is unchanged

#### Scenario: Record was lost

- **WHEN** the record is missing for a data disk that an earlier root has used, and the runtime becomes ready
- **THEN** the new record says unknown, and not that there is no exOS state

#### Scenario: Provider dropped by an upgrade

- **WHEN** an upgrade to an image without some provider commits
- **THEN** the record still has the name and version of that provider

### Requirement: Rollback of the exOS state

A rollback SHALL restore only the root if the Incus package is equal and, for each name in the image of that root, the record of the data disk has the same version or does not have the name. With an unknown record it SHALL NOT restore only the root of an image that has state versions. Otherwise it SHALL need a data copy that matches both, or be refused. The backup's own data copy matches its root by construction, and for a root whose image has state versions, a later backup's copy matches only if its record is known. A data copy SHALL be restored as a whole, so that Incus, the workloads, exOS, its providers and the signing key are from the same moment. A backup SHALL keep the record of the state versions of its data copy and the state versions of the image of its root. An upgrade that fails before its commit SHALL leave the exOS state unchanged. Rollback and reset SHALL say that Macus will report the journal as changed, if they restore older data or delete the state, and name the command to accept it.

#### Scenario: Rollback with the same versions

- **WHEN** the owner goes back to a root with the same Incus package and the same state versions
- **THEN** the data disk stays, and the journal continues with the same key

#### Scenario: Rollback to an image with a dropped provider

- **WHEN** an upgrade with equal versions dropped a provider and made no copy, and the owner goes back
- **THEN** the root is restored alone, and the provider continues with its receipts and outcomes

#### Scenario: Unknown record

- **WHEN** the record is unknown and the image of the selected root has state versions
- **THEN** the rollback uses a data copy that matches or is refused, and never the root alone

#### Scenario: Unknown record and a root from before this change

- **WHEN** the record is unknown, the image of the selected root has no state versions, and its Incus package and pool are the ones of the data disk
- **THEN** the root is restored alone, and the exOS datasets are neither mounted nor changed

#### Scenario: Rollback across a converted state

- **WHEN** the upgrade raised a state version and the owner goes back
- **THEN** the data copy is restored after `--discard-data-since-upgrade`, and an older exOS never opens the converted state

#### Scenario: No matching copy

- **WHEN** the root needs another state version than the data disk has and no backup has a matching copy
- **THEN** the rollback is refused and nothing is changed

#### Scenario: Failed upgrade

- **WHEN** a new root fails its verification and the previous root is restored
- **THEN** exOS has not started on the new root, and its state is the one from before the upgrade

#### Scenario: Reset

- **WHEN** the owner confirms a runtime reset after Macus has pinned a key
- **THEN** the reset says that the new appliance will have another key and names `macus exos journal accept`
