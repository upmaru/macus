# In-app assistant

## Purpose

Help Macus owners find resources and prepare reviewable policy drafts using on-device language inference in the optional native app.

## ADDED Requirements

### Requirement: Local inference and graceful fallback

The initial assistant SHALL use Apple’s on-device system model when available. It SHALL keep inference local and ordinary app navigation usable when generation is unavailable. Headless services SHALL operate independently of the assistant.

#### Scenario: Model unavailable

- **WHEN** the system model is unavailable or becomes unavailable during a request
- **THEN** the app reports that condition, offers ordinary search or navigation, and sends no prompt to another model.

### Requirement: Grounded finding

The assistant SHALL resolve a request against available app destinations, bundled help and authorized resources on the selected target. It SHALL link to a verified result or explain missing or ambiguous evidence. A target or identity change SHALL invalidate prior resource references and pending requests.

#### Scenario: Find a directly managed container

- **WHEN** the owner asks for the one visible staging container and the appliance has no model provider or agent runner
- **THEN** the result opens the matching container in the current target.

#### Scenario: Same name in two projects

- **WHEN** two visible containers match and the request identifies neither project
- **THEN** chat offers the two project-qualified choices and waits for the owner to choose.

#### Scenario: Old target responds late

- **WHEN** the owner changes targets while a lookup is in flight
- **THEN** the late result cannot appear in the new conversation or open a destination on the new target.

### Requirement: Bounded policy edits

The assistant SHALL resolve the principal, target, project and operation of a proposed edit against authorized policy data. It SHALL prepare a complete draft from the current base revision, preserving every unrelated grant. Ambiguity, an unsupported edit or an incomplete base SHALL prevent submission.

#### Scenario: Add one operation

- **WHEN** the owner asks to also allow one supported operation in staging
- **THEN** the preview identifies that principal, operation, target and project, and the semantic diff contains only the requested addition.

#### Scenario: A restriction changes existing grants

- **WHEN** the owner says “only staging” and the principal already has that operation in another project
- **THEN** the assistant identifies the conflicting scope and obtains clarification before preparing any broader edit.

### Requirement: Draft submission and owner review

Only an explicit owner submission of the displayed preview SHALL send a draft through the public gateway under the assistant’s revocable, target-bound principal. Chat SHALL expose ExOS’s draft status, diff and widening or refusal information and link to owner review. Chat SHALL have no action to apply or reject policy or execute arbitrary operations.

#### Scenario: Review a submitted draft

- **WHEN** the owner submits a preview and ExOS flags a widening
- **THEN** Macus shows the returned draft and widening mark on the review path, and the active grants remain unchanged.

#### Scenario: Capability missing or revoked

- **WHEN** the policy-drafts capability is absent or the assistant lacks the required scope
- **THEN** the app reports policy drafting or submission as unavailable and offers authorized navigation.

#### Scenario: Stale preview or uncertain result

- **WHEN** the base revision changes before submission or a reply is lost
- **THEN** Macus requires a fresh review for a changed base and reconciles an uncertain submission without blindly resending it.

### Requirement: Evidence for a smaller model

Evaluation SHALL compare Apple’s initial backend, a fine-tuned model with 50–100 million total inference parameters, SmolLM2-135M-Instruct and FunctionGemma 270M on the same held-out Macus tasks. It SHALL report finding and drafting outcomes separately, including clarification, prohibited effects, quantized accuracy and on-device cost where applicable.

#### Scenario: A model qualifies only for finding

- **WHEN** a small model meets the finding criteria but produces an unrelated grant change in the policy suite
- **THEN** the report records the policy failure separately, with its fixture and resulting diff, and does not recommend it for drafting.

#### Scenario: An evaluation arm lacks hardware evidence

- **WHEN** a candidate has only fixture accuracy or is unavailable on the test system
- **THEN** the report identifies the missing evidence and does not claim on-device qualification or switch the production backend.
