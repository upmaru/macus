# Spec Delta

## ADDED Requirements

### Requirement: Client certificate for exOS made in the appliance

The appliance SHALL make the pair of private key and client certificate with which the Incus provider of exOS signs in to Incus. It SHALL do so as root, after Incus and the exOS state are ready and before the provider starts.

- The pair SHALL be complete and tested before it gets its name, and SHALL lie in the dataset of the checkpoint key, for root only. The provider SHALL get it only as a credential of its own service.
- The appliance SHALL make a pair only if there is none or the owner replaces it. It SHALL NOT change or replace one that is damaged, exchanged or not valid, and SHALL then refuse and keep the provider off.
- The private key SHALL NOT leave the data disk and its backups, and SHALL NOT appear in health, logs, errors, arguments, environment variables or an image.
- The certificate SHALL have an entry in Incus of the type `client` that is always restricted. The appliance SHALL add the entry only for a pair that Incus has not accepted before. If the entry of an accepted pair is gone, it SHALL NOT add it again.
- A refusal SHALL stop only the provider. exOS core, other providers, Incus and the workloads SHALL run on.
- On a new root the step SHALL NOT run before the exOS seed has arrived.

#### Scenario: First start

- **WHEN** the appliance gets its first seed and has no pair
- **THEN** it makes one and adds it to Incus as a restricted client without a project, and only then the provider starts

#### Scenario: Normal start and upgrade

- **WHEN** the appliance starts again, or an upgraded root is committed
- **THEN** pair and entry are the same as before

#### Scenario: Interrupted first start

- **WHEN** the appliance stops while the pair is made, or after that and before Incus has accepted it
- **THEN** the next start ends with exactly one complete pair and one entry in Incus

#### Scenario: Pair is missing

- **WHEN** the directory of the pair is gone and its dataset is there
- **THEN** a new pair is made, the entry of the old one is removed from Incus, and the log and Macus say that it is new

#### Scenario: Damaged or exchanged pair

- **WHEN** one of the files is missing or does not load, the two do not belong together, or the certificate is not the one that was noted when the pair was made
- **THEN** no file and no entry is changed, the provider stays off, and health gives `pair_damaged` or `pair_foreign`

#### Scenario: Entry removed in Incus

- **WHEN** somebody removes the entry of an accepted certificate from Incus
- **THEN** within a minute the provider is stopped and health says `entry_removed`
- **AND** the entry is not added again, also not at the next start

#### Scenario: Failed upgrade

- **WHEN** a new root fails before its commit
- **THEN** the step has not run on it, and pair and entry are unchanged

### Requirement: Incus listener inside the appliance only

Incus SHALL accept the connections of the provider on one loopback address of the appliance that nothing outside the appliance can reach, also not through the port relay of Macus. The appliance SHALL set this address itself and SHALL NOT replace an address that it did not set. Before the provider starts, the appliance SHALL connect once and compare the certificate served there with the one that Incus names on its Unix socket. It SHALL pass the address and that fingerprint to the provider, and SHALL pass a changed fingerprint on within a minute.

#### Scenario: From the Mac

- **WHEN** a program on the Mac asks the port relay for the port of the listener, or connects to the network address of the VM
- **THEN** it does not reach Incus

#### Scenario: From an instance

- **WHEN** an instance on the bridge connects to the address
- **THEN** it does not reach Incus

#### Scenario: Another program in the VM

- **WHEN** a service without the private key connects
- **THEN** Incus treats it as an unknown client and gives it no project

#### Scenario: Address set by the owner

- **WHEN** Incus already has another network address
- **THEN** the address stays, the provider stays off, and health says `listener_conflict`

#### Scenario: Port is taken

- **WHEN** another program has the port when the step runs
- **THEN** health says `listener_unavailable`, and the provider starts without a restart of the appliance after the port is free

#### Scenario: Incus gets a new certificate

- **WHEN** the certificate of Incus changes while the appliance runs
- **THEN** the provider is restarted with the new fingerprint

### Requirement: Projects of the exOS certificate

Only the guest helper SHALL change the projects of the entry in Incus, and only to the list that the Mac has sent in the current start of the appliance.

- Before the provider can run after a start, the step SHALL empty the list in Incus. It SHALL stay empty until the Mac has sent one.
- The helper SHALL take the list on a port that admits only the Mac, whole, with a number. It SHALL refuse a lower number than the last one of this start, the same number with another list, a malformed list and more than 16 projects, and SHALL then change nothing.
- It SHALL cover a project only if it exists and is restricted in Incus. It SHALL report every other one with the reason, cover the rest, and check again at least once a minute.
- It SHALL compare the entry with the list at least once a minute, put back every difference and report that it did.

#### Scenario: List arrives

- **WHEN** the Mac sends the list `agents`, and that project exists and is restricted
- **THEN** the certificate covers exactly `agents`, and the answer and health say so

#### Scenario: Old backup

- **WHEN** a backup with its data is restored in which the certificate covers `agents` and `builds`, and the owner has closed `builds` since
- **THEN** the provider can use no project until the list of the Mac has arrived, and after that only `agents`

#### Scenario: Late message

- **WHEN** a list with the number 11 arrives after the one with the number 12
- **THEN** it is refused and nothing is changed

#### Scenario: Project not usable

- **WHEN** one of two projects does not exist or is not restricted
- **THEN** the certificate covers only the other one, and health names the first with its reason
- **AND** once the owner has repaired it, the certificate covers it without a new message

#### Scenario: Changed by hand

- **WHEN** somebody adds a project to the entry, takes one off or turns off its restriction
- **THEN** within a minute the entry is as before, and health has the time and the kind of the correction

#### Scenario: Restart of exOS alone

- **WHEN** a new seed restarts exOS and its providers
- **THEN** the certificate covers the list of this start again without a new message

### Requirement: Replacing the exOS certificate in the appliance

The helper SHALL replace the pair only on a request of the Mac that names the fingerprint of the present one, or that there is none if the pair is too damaged to tell. The old entry SHALL be gone from Incus before the provider runs with the new pair. A replacement that was interrupted SHALL be finished at the next start. A request that names another fingerprint SHALL change nothing and SHALL be answered with the present one.

#### Scenario: Replacement

- **WHEN** the Mac asks to replace the present certificate
- **THEN** the provider runs with a new pair, Incus has only the new entry, and the old key opens nothing

#### Scenario: Stop in the middle

- **WHEN** the appliance stops after any step of a replacement
- **THEN** the next start ends with one pair and its entry, and the old certificate is not in Incus

#### Scenario: Repeated request

- **WHEN** the same request arrives again after it was done
- **THEN** nothing is changed, and the answer has the new fingerprint

### Requirement: Access of exOS to Incus in guest health

The exOS part of guest health SHALL have the state of this access: `absent`, `waiting`, `ready` or `refused`. It SHALL also have the reason, the fingerprint and the end of validity of the certificate, the number and projects of the list in force, each project that was left out with its reason, and the last correction. It SHALL NOT make the guest unhealthy.

#### Scenario: Before the list

- **WHEN** the provider runs and the Mac has not sent a list in this start
- **THEN** the state is `waiting` and the list in force is empty

#### Scenario: Image without this step

- **WHEN** the image has no such unit
- **THEN** the state is `absent`, and a list is refused without any change
