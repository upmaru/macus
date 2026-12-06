# Spec Delta

## ADDED Requirements

### Requirement: exOS appliance provisioning

Macus SHALL provision exOS (NixOS) appliance images built by upmaru/macus-appliance with image record format 2 alongside Alpine images. On an exOS root the guest helpers SHALL run under systemd from the units the image carries, and SHALL NOT install packages, register services or change the image's baked configuration. The bootstrap SHALL verify the image before it writes `/var/lib/tama-guest/enabled`, and only then start persistent storage, Incus through the bounded guard, and the vsock bridge, in that order. Provisioning observations SHALL be the same lines on both bases.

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

A seed for an exOS image SHALL carry the format 2 expected record and the guest helpers, and SHALL NOT carry a `runcmd`. Draft qualification SHALL accept pins with `image_format: 2`, an `exos-<NixOS release>-<channel>-<n>` ID, `nixos_release`, `system_path`, `closure_sha256` and `kernel_release`, and SHALL reject pins that mix format 1 and format 2 fields or whose ID names another channel or NixOS release.

#### Scenario: exOS draft pins

- **WHEN** draft qualification loads valid format 2 pins
- **THEN** the seed carries the format 2 record and no `runcmd`

#### Scenario: Mixed pins

- **WHEN** format 2 pins also name an Alpine branch, or omit the image format
- **THEN** draft qualification refuses them before acquiring the archive

### Requirement: Published exOS LTS catalog

After qualification and publication, Macus SHALL pin the measured exOS LTS release as the sole default for new runtimes and as the target for explicit upgrades. The generated catalog SHALL bind the release URL, measured archive and disk sizes and digests, package versions, build provenance and format 2 identity to the same release. Macus SHALL preserve the previously shipped Alpine LTS package pin for exact-ID lookup when planning upgrades of older states.

#### Scenario: Start an existing Alpine runtime

- **WHEN** an existing Alpine runtime starts after the catalog pin changes
- **THEN** Macus boots that runtime's existing root and data disks

#### Scenario: Plan an upgrade from the Alpine creation journal

- **WHEN** an older state records the previous Alpine LTS catalog ID and has no recorded Incus package
- **THEN** Macus uses that Alpine entry's package as the source and the pinned exOS LTS package as the target
