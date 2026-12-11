# Spec Delta

## ADDED Requirements

### Requirement: Batch execute

Macus `execute` SHALL accept the tama-dex batch form with 1 to 32 steps and `on_error`, SHALL validate every step before dispatching any, and SHALL return each step's outcome as `ok`, `failed`, `not_run` or `unknown`. A step whose outcome is `unknown` SHALL NOT be retried.

#### Scenario: Build in one call

- **WHEN** an agent executes three `instance.exec` steps in one batch
- **THEN** it receives three step outcomes in one response.

#### Scenario: Refused step

- **WHEN** one step lacks the caller's scope
- **THEN** the batch is refused and no step runs.

### Requirement: One request to ExOS

When all steps belong to ExOS, Macus SHALL send the batch as one `POST /executions` with `steps`, signed with one assertion covering the whole body.

#### Scenario: Single round trip

- **WHEN** a five-step ExOS batch is executed
- **THEN** Macus sends exactly one request to ExOS for it.

### Requirement: Sequential fallback

For executors without batch support, Macus SHALL run steps in order through tama-dex's fallback, honouring `on_error`.

#### Scenario: Before ExOS routing

- **WHEN** a batch targets operations Macus still runs itself
- **THEN** the steps run in order and stop at the first failure by default.
