# Delta for service-delivery

## ADDED Requirements

### Requirement: Shared LaunchAgents folder scan

Before activating a service, start SHALL check the property lists in the user's LaunchAgents folder for jobs that target the selected state. A property list that does not target the state MUST NOT stop start because of its owner, its file type or its syntax. A property list that targets the state and is owned by another user or is a symlink SHALL be a conflict whatever its label. Start MUST NOT read more than about 1 MiB of a property list owned by another user or reached through a symlink, and SHALL treat a larger one as a file that cannot be read. A file that cannot be read or parsed SHALL be a conflict when its name belongs to Macus or a legacy service or when its readable bytes name the state; otherwise start SHALL skip it and report its name once as a diagnostic. The scan MUST NOT change any property list. Macus's own property list destinations SHALL keep requiring a regular file owned by the user.

#### Scenario: Unrelated property list owned by another user

- **WHEN** the folder contains a readable property list that another user owns and that does not target the selected state
- **THEN** start continues without a diagnostic and leaves the file unchanged

#### Scenario: Unrelated symlink

- **WHEN** the folder contains a symlink to a property list that does not target the selected state
- **THEN** start continues without a diagnostic

#### Scenario: Unrelated file that cannot be checked

- **WHEN** the folder contains a malformed or unreadable property list whose name and readable bytes do not refer to Macus or the selected state
- **THEN** start continues and reports once that it could not check that file

#### Scenario: Oversized file

- **WHEN** the folder contains a symlink to a file larger than 1 MiB
- **THEN** start reads no more than the limit and treats the file as one that cannot be checked

#### Scenario: Foreign file that targets the state

- **WHEN** a property list owned by another user, or reached through a symlink, targets the selected state
- **THEN** start fails with a conflict before activating a service and preserves the file and runtime data

#### Scenario: Unverifiable file that may target the state

- **WHEN** a file that cannot be read or parsed has a Macus or legacy service name, or its readable bytes name the selected state
- **THEN** start fails with a conflict that names the file and activates no service
