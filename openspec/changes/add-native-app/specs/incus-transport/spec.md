# Spec Delta

## ADDED Requirements

### Requirement: Runtime state stream

The private control endpoint SHALL provide a streaming read that sends the full runtime status when a reader connects and again whenever the status's state, running operation, phase or last error changes, so that the server does not sample status. A change of elapsed time alone SHALL NOT be sent. A guest that stops unexpectedly or loses health while a reader is connected SHALL be reported on the stream without any client reading status. The stream SHALL exist only on the owner-only Unix transport and MUST NOT be exposed as a public route. The number of concurrent readers SHALL be bounded, and a disconnected reader SHALL be released.

#### Scenario: Transition

- **WHEN** the runtime moves from starting to ready while a reader is connected
- **THEN** the reader receives the ready status

#### Scenario: Provisioning phase

- **WHEN** the runtime stays starting while its reported phase changes during a start or an upgrade
- **THEN** the reader receives a status with the new phase

#### Scenario: Guest stops unexpectedly

- **WHEN** the guest stops while the runtime is ready, a reader is connected and no client reads status
- **THEN** the reader receives the resulting status

#### Scenario: Reader limit

- **WHEN** a reader connects while the maximum number of readers is connected
- **THEN** it is refused with a bounded failure and existing readers continue
