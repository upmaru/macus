# Spec Delta

## ADDED Requirements

### Requirement: Version of the exOS state in upgrades

Upgrade SHALL also compare the versions of the exOS state, in addition to the Incus package. The catalog SHALL name the state version of exOS and of each provider in an image. The host SHALL record the versions that the guest reports once the exOS state is mounted, beside the identity of the pool and not with the root. For each name that both sides have, a higher version in the target SHALL make the upgrade migrating even if the Incus package is equal, and a lower one SHALL refuse the upgrade before the runtime is stopped. A name that only one side has SHALL NOT change the class. A record that cannot be read SHALL make the upgrade migrating. The plan SHALL say that the exOS state is the reason for the copy.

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

### Requirement: Rollback of the exOS state

A rollback SHALL restore only the root if the Incus package is equal and each state version that the image of that root names equals the one of the data disk. Otherwise it SHALL need a data copy that matches both, or be refused. A data copy SHALL be restored as a whole, so that Incus, the workloads, exOS, its providers and the signing key are from the same moment. A backup SHALL record the state versions of its data and those of the image of its root. An upgrade that fails before its commit SHALL leave the exOS state unchanged. Rollback and reset SHALL say that Macus will report the journal as changed, if they restore older data or delete the state, and name the command to accept it.

#### Scenario: Rollback with the same versions

- **WHEN** the owner goes back to a root with the same Incus package and the same state versions
- **THEN** the data disk stays, and the journal continues with the same key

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
