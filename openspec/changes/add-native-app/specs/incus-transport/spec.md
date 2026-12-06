# Spec Delta

## ADDED Requirements

### Requirement: Runtime state stream

The private control endpoint SHALL provide a streaming read that sends the full runtime status when a reader connects and again whenever the status's state, running operation, phase, last error or Incus access changes, so that the server does not sample status. Each status SHALL say whether Incus is open to clients, and SHALL report it closed whenever the daemon would refuse a client stream, including while an upgrade has closed access and the runtime state is still ready. A change of elapsed time alone SHALL NOT be sent. A guest that stops unexpectedly or loses health while a reader is connected SHALL be reported on the stream without any client reading status. The stream SHALL exist only on the owner-only Unix transport and MUST NOT be exposed as a public route. The number of concurrent readers SHALL be bounded, and a disconnected reader SHALL be released.

#### Scenario: Transition

- **WHEN** the runtime moves from starting to ready while a reader is connected
- **THEN** the reader receives the ready status

#### Scenario: Provisioning phase

- **WHEN** the runtime stays starting while its reported phase changes during a start or an upgrade
- **THEN** the reader receives a status with the new phase

#### Scenario: Upgrade closes Incus while ready

- **WHEN** an upgrade closes Incus to clients before reading the guest's inventory, while the runtime state is still ready and a reader is connected
- **THEN** the reader receives a status that reports Incus closed with the state still ready, and a status reporting it open again only once the upgrade ends

#### Scenario: Guest stops unexpectedly

- **WHEN** the guest stops while the runtime is ready, a reader is connected and no client reads status
- **THEN** the reader receives the resulting status

#### Scenario: Reader limit

- **WHEN** a reader connects while the maximum number of readers is connected
- **THEN** it is refused with a bounded failure and existing readers continue
