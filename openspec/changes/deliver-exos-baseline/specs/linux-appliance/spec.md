# Spec Delta

## ADDED Requirements

### Requirement: Baseline stored in the appliance

The guest helper SHALL take the baseline on a port that admits only the Mac, and SHALL store exactly these bytes in the policy directory of exOS on the root disk. It SHALL replace the file in one step. Only root SHALL be able to write the file, and exOS SHALL be able to read it. The helper SHALL NOT restart exOS for it. It SHALL give the report of exOS back to the Mac unchanged, and SHALL NOT put it into health. No image SHALL contain a baseline.

The baseline SHALL NOT be needed for exOS, Incus or the workloads to run.

#### Scenario: Same bytes twice

- **WHEN** the Mac sends a baseline that exOS has already read
- **THEN** the file stays as it is

#### Scenario: New baseline while exOS runs

- **WHEN** the Mac sends another baseline
- **THEN** the file is replaced, exOS keeps running, and its report names the new file within a few seconds

#### Scenario: Interrupted write

- **WHEN** the helper stops while it stores a baseline
- **THEN** the directory has the whole earlier file or the whole new one

#### Scenario: Another sender

- **WHEN** something else than the Mac connects to the port
- **THEN** the helper closes the connection and changes nothing

#### Scenario: Appliance without the directory

- **WHEN** the appliance is from before this change
- **THEN** the answer is `unsupported`, and nothing is written

#### Scenario: Before the seed

- **WHEN** a new root has no seed yet and the Mac sends a baseline
- **THEN** the helper stores it, does not start exOS for it, and answers without a report

#### Scenario: Answer lost

- **WHEN** the Mac gets no valid answer to a baseline that it has sent
- **THEN** it does not count as stored, and nothing sends it again before the state was read

### Requirement: Host among the targets of the seed

The exOS seed SHALL list the host ID as a target, beside the target that agents use if that has another name. The guest helper SHALL refuse a seed whose targets lack the host ID.

#### Scenario: Two names

- **WHEN** agents use the target `local` and the host has another ID
- **THEN** the seed lists both, and the helper takes it

#### Scenario: Host missing

- **WHEN** a seed lists only the target `local`
- **THEN** the helper refuses it, and the installed seed stays
