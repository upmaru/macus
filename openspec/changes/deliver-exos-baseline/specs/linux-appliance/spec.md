# Spec Delta

## ADDED Requirements

### Requirement: Baseline stored in the appliance

The guest helper SHALL take the baseline on a port that admits only the Mac, and SHALL store exactly these bytes in the policy directory of exOS on the root disk. It SHALL replace the file in one step and SHALL NOT leave another file in that directory. It SHALL restart exOS once if the Mac asks for it and exOS has not read these bytes yet, and otherwise not. It SHALL give the report of exOS back to the Mac unchanged, and SHALL NOT put it into health. No image SHALL contain a baseline.

The baseline SHALL NOT be needed for exOS, Incus or the workloads to run.

#### Scenario: Same bytes twice

- **WHEN** the Mac sends a baseline that exOS has already read
- **THEN** the file stays and exOS is not restarted

#### Scenario: For the next start

- **WHEN** the Mac sends a baseline for the next start
- **THEN** the file is replaced, exOS runs on, and the report still names the earlier file

#### Scenario: Interrupted write

- **WHEN** the helper stops while it stores a baseline
- **THEN** the directory has the whole earlier file or the whole new one

#### Scenario: Another sender

- **WHEN** something else than the Mac connects to the port
- **THEN** the helper closes the connection and changes nothing

#### Scenario: Appliance without the directory

- **WHEN** the appliance is from before this change
- **THEN** the answer is `unsupported`, and nothing is written
