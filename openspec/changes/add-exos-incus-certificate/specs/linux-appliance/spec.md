# Spec Delta

## ADDED Requirements

### Requirement: exOS access program in the appliance

The appliance SHALL run the access program of exOS after Incus and the exOS state are ready, and only if the exOS seed exists. Its state SHALL be on the data disk, in the dataset of the checkpoint key, for root only. No image SHALL contain a key or a certificate for it. exOS core, Incus, the bridge and the workloads SHALL NOT depend on it.

#### Scenario: Upgrade

- **WHEN** a new root is started and not committed
- **THEN** the program does not run on it
- **AND** after the commit it uses the same certificate as before

#### Scenario: Program refuses

- **WHEN** the program refuses because its files are damaged
- **THEN** the guest stays healthy, and Incus, exOS core and the workloads run on

### Requirement: Incus listener inside the appliance only

Incus SHALL accept the certificate of exOS on one loopback address of the appliance. Nothing outside the appliance SHALL reach that address, also not through the port relay of Macus. The appliance SHALL set it only if Incus has no network address, and SHALL NOT replace another one.

#### Scenario: From the Mac

- **WHEN** a program on the Mac asks the port relay for the port of the listener, or connects to the network address of the VM
- **THEN** it does not reach Incus

#### Scenario: From an instance

- **WHEN** an instance on the bridge connects to the address
- **THEN** it does not reach Incus

#### Scenario: Address set by the owner

- **WHEN** Incus already has another network address
- **THEN** the address stays, exOS cannot use Incus, and health says `listener_conflict`

### Requirement: Signed list handed over unchanged

The guest helper SHALL take the signed list on a port that admits only the Mac, and SHALL hand exactly these bytes to the program. It SHALL NOT change the certificate or its projects itself. It SHALL report the program's state in the exOS part of health at least once a minute, `waiting` while there is no seed, `absent` for an image without the program, `unavailable` while a program that should run does not answer, and `unknown` before the first check. When the Mac asks for the report itself, the helper SHALL ask the program at that moment. It SHALL NOT keep an earlier report after a check that failed. That state SHALL NOT make the guest unhealthy.

#### Scenario: List arrives

- **WHEN** the Mac sends a list
- **THEN** the program gets the same bytes, and the answer to the Mac is the program's

#### Scenario: Another sender

- **WHEN** something else than the Mac connects to the port
- **THEN** it is refused, and the program gets nothing

#### Scenario: Program does not answer

- **WHEN** the program does not run or gives no valid answer in time
- **THEN** the Mac gets an error, health says `unavailable`, and the guest stays healthy

#### Scenario: Image without the program

- **WHEN** a list is sent to an image without the program
- **THEN** it is refused, nothing is changed, and health says `absent`
