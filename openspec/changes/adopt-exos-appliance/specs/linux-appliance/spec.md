# Spec Delta

## ADDED Requirements

### Requirement: exOS appliance provisioning

Macus SHALL provision exOS (NixOS) appliance images built by upmaru/macus-appliance with image record format 2. The guest helpers SHALL run under systemd from the units the image carries, and SHALL NOT install packages, register services or change the image's baked configuration. The bootstrap SHALL verify the image before it writes `/var/lib/tama-guest/enabled`, and only then start persistent storage, Incus through the bounded guard, and the vsock bridge, in that order. Provisioning SHALL use the existing Macus observation protocol.

#### Scenario: Verification precedes storage

- **WHEN** an exOS root boots for the first time
- **THEN** the image is verified before the enabled marker exists, and storage, Incus and the bridge start only after it

#### Scenario: Image mismatch

- **WHEN** the record differs from the seed, the booted kernel or system store path differs from the record, or `/etc/hostid` holds a nonzero host ID
- **THEN** provisioning fails with `code=image_mismatch`, the enabled marker is not written and Incus never starts

#### Scenario: Later boots

- **WHEN** a completed exOS appliance boots again
- **THEN** systemd starts storage, Incus and the bridge, and the bootstrap reports it is already complete

#### Scenario: Incus crash under systemd

- **WHEN** `incus.service` fails during boot
- **THEN** the guard copies the unit's journal to the console as evidence, restarts it a bounded number of times and otherwise fails with `code=incus_crashed`

### Requirement: exOS seed and draft qualification

A seed for an exOS image SHALL carry the format 2 expected record and the guest helpers, and SHALL NOT carry a `runcmd`. Draft qualification SHALL accept pins with `image_format: 2`, an `exos-<NixOS release>-<channel>-<n>` ID, `nixos_release`, `system_path`, `closure_sha256` and `kernel_release`, and SHALL reject other formats, mixed fields or IDs naming another channel or NixOS release.

#### Scenario: exOS draft pins

- **WHEN** draft qualification loads valid format 2 pins
- **THEN** the seed carries the format 2 record and no `runcmd`

#### Scenario: Mixed pins

- **WHEN** format 2 pins also name an Alpine branch, or omit the image format
- **THEN** draft qualification refuses them before acquiring the archive

### Requirement: Published exOS LTS catalog

After qualification and publication, Macus SHALL ship only the measured exOS LTS release in its appliance catalog. The generated entry SHALL bind the release URL, measured archive and disk sizes and digests, package versions, build provenance and format 2 identity to the same release.

#### Scenario: Start a new runtime

- **WHEN** `macus start` provisions an absent runtime
- **THEN** Macus acquires the pinned exOS LTS release and renders the expected format 2 record

#### Scenario: An earlier appliance format is proposed for the catalog

- **WHEN** an entry supplies a format 1 image
- **THEN** the shipped-catalog check refuses it
