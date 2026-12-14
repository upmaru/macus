# Spec Delta

## ADDED Requirements

### Requirement: Batch execute

Macus `execute` SHALL recognize the TamaDEX batch form with 1 to 32 steps and optional `on_error` (`stop` by default), SHALL validate every step before dispatching any, and for a completed batch SHALL return each step's outcome as `ok`, `failed`, `not_run` or `unknown`. A step whose outcome is `unknown` SHALL NOT be retried.

#### Scenario: Build in one call

- **WHEN** an agent executes three admitted `incus_instance_exec` steps on a batch-capable ExOS route
- **THEN** it receives three step outcomes in one response.

#### Scenario: Refused step

- **WHEN** one step lacks the caller's scope
- **THEN** the batch is refused and no step runs.

### Requirement: One request to ExOS

For an admitted batch on a compatible ExOS host with one verified routing source, target and provider, Macus SHALL send the batch as one `POST /executions` with `steps`, signed with one assertion covering the whole body.

#### Scenario: Single round trip

- **WHEN** a five-step ExOS batch is executed
- **THEN** Macus sends exactly one request to ExOS for it.

### Requirement: Explicit batch support

Macus SHALL keep the existing local executors single-call only. For a batch that passes ordinary preflight, a registered source without batch support SHALL return `not_batchable` with `dispatched: false`. An ExOS route SHALL require a batch adapter and a compatible target. Macus SHALL NOT split a remote batch into single calls or use local fallback for it.

#### Scenario: Current registrations

- **WHEN** a caller with `incus.read` submits two valid `incus_server_get` steps to the existing local Incus executor
- **THEN** Macus returns `not_batchable` with `dispatched: false` and the Incus fixture receives no request.

#### Scenario: Target lacks batch support

- **WHEN** a remote batch passes preflight but the ExOS target lacks batch support
- **THEN** Macus refuses it before sending any execution request.

### Requirement: Conditional local fallback

A local executor without `execute_batch/2` MAY run sequentially only with trusted `batch_fallback: :local` registration and one side-effect-free `validate_batch/2` call over the full ordered batch and mode. Only `:ok` SHALL allow the first `execute/2`. A missing or faulty validator SHALL yield `not_batchable` with no dispatch. After admission, an operation failure SHALL halt local dispatch under `stop` and permit the next step under `continue`. An uncertain outcome SHALL always halt local dispatch and leave the unstarted suffix `not_run`. An executor exporting `execute_batch/2` SHALL take the batch path exclusively.

#### Scenario: Late ineligible step on an opted-in local fixture

- **WHEN** the validator reports `{:error, 3, :not_batchable}` for an interactive third step
- **THEN** Macus returns `not_batchable` with `details.step` equal to 3 and `dispatched: false`
- **AND** neither `stop` nor `continue` permits any step to run.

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
