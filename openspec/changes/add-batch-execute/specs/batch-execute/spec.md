# Spec Delta

## ADDED Requirements

### Requirement: Batch execute

Macus `execute` SHALL accept the tama-dex batch form with 1 to 32 steps and `on_error`, SHALL validate every step before dispatching any, and for a completed batch SHALL return each step's outcome as `ok`, `failed`, `not_run` or `unknown`. A step whose outcome is `unknown` SHALL NOT be retried.

#### Scenario: Build in one call

- **WHEN** an agent executes three `incus_instance_exec` steps in one batch
- **THEN** it receives three step outcomes in one response.

#### Scenario: Refused step

- **WHEN** one step lacks the caller's scope
- **THEN** the batch is refused and no step runs.

### Requirement: One request to ExOS

For an admitted batch on a compatible ExOS host with one verified routing source, target and provider, Macus SHALL send the batch as one `POST /executions` with `steps`, signed with one assertion covering the whole body.

#### Scenario: Single round trip

- **WHEN** a five-step ExOS batch is executed
- **THEN** Macus sends exactly one request to ExOS for it.

### Requirement: Sequential fallback

For local executors without batch support, Macus SHALL run steps in order through tama-dex's fallback, honouring `on_error`.

#### Scenario: Before ExOS routing

- **WHEN** a batch targets operations Macus still runs itself
- **THEN** the steps run in order and stop at the first failure by default.

### Requirement: Batch admission and approval

The gateway SHALL check every step before forwarding, enforcing one verified routing source, one target, one compatible provider binding, all single-call mount and credential checks, and the 32-step limit. It SHALL return `mixed_sources` for mixed routing sources without splitting the batch. An otherwise valid 33-step call SHALL return `batch_too_large` before schema error mapping. An approval or refusal SHALL report no operation dispatched. A pending execution SHALL be recovered by ID without another submission.

#### Scenario: Mixed skill and core calls

- **WHEN** a batch combines an `exos_skills` alias with an `exos` call
- **THEN** the gateway refuses with `mixed_sources` before sending an execution request.

#### Scenario: Review the batch

- **WHEN** ExOS pauses a batch for approval
- **THEN** the gateway returns `approval_required` with `execution_id`, `plan_id`, `plan_digest` and `step_id` and displays the complete preview
- **AND** the owner decision is bound to that execution, pending step and digest without a second batch submission.

### Requirement: Stable batch identity and recovery

A batch request SHALL bind `dispatch_id`, explicit `on_error` and ordered steps with unique `step_id`, `operation_id`, `contract_version` and `input` to one signed inline body. A changed request under the same ID SHALL conflict. The gateway SHALL preserve verified step outcomes and report all missing outcomes as `unknown` unless non-dispatch is established.

#### Scenario: Short remote reply

- **WHEN** only the first three receipts of a five-step batch arrive
- **THEN** the final two outcomes are both `unknown`, with no replay or local fallback.

#### Scenario: Confirmed stop

- **WHEN** ExOS confirms that only step 1 completed and step 2 was in flight at restart
- **THEN** a three-step batch reports `ok`, `unknown`, `not_run` even under `continue`.
