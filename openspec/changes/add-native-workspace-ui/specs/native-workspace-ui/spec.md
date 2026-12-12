## ADDED Requirements

### Requirement: Workspace presentation and data isolation

The optional Macus client SHALL offer native navigation for Overview, Instances, Agents, Network, Policy, Models and Access Log. It SHALL display the selected state and distinguish live data, stale observations and unavailable capabilities. The production executable MUST NOT include illustrative workspace records or perform simulated approvals.

#### Scenario: Absent or unreachable gateway

- **WHEN** the selected directory has no published endpoint or the connection fails
- **THEN** the owner sees the appropriate status and recovery information, with no sample runtime, agent or policy values

#### Scenario: Inspect the workspace

- **WHEN** the user opens a workspace destination
- **THEN** the app presents available observations or an explanation of the missing capability without starting a workload

### Requirement: Interactive relationship graphs

The production client SHALL draw observed network relationships on a full-area native canvas with floating controls, selectable details, pan, zoom and reset. It SHALL show only resources supported by current observations and explain missing feeds.

#### Scenario: Gateway and runtime only

- **WHEN** the gateway is published without a project topology feed
- **THEN** Network shows the gateway without project filters and adds an appliance only for a current runtime observation

#### Scenario: No agent feed

- **WHEN** the owner opens Agents without a relationship feed
- **THEN** the client explains the unavailable capability without drawing sample agents

### Requirement: Design review

A separate design review entry point SHALL use the same native views with representative data for the workspace, instance tabs, onboarding, menu status, connection review and plan review. It MUST NOT call the real gateway or authorize any operation.

#### Scenario: Review planned workflows

- **WHEN** a designer inspects a policy draft, enrollment or plan in the review entry point
- **THEN** the state is explicitly illustrative and isolated from the owner's Macus state

### Requirement: Design review graphs

Design Review SHALL use the shared interactive canvas to demonstrate project filtering, external orchestration and optional delegation with illustrative data.

#### Scenario: Direct execution

- **WHEN** an external client operates on an instance without delegating
- **THEN** the graph connects the client to that instance and permits inspection of the activity without an in-container agent

#### Scenario: Delegated execution

- **WHEN** an external client delegates to pi inside an instance
- **THEN** the graph distinguishes the delegation edge and the agent's instance, and retains external operations alongside it

#### Scenario: Network selection

- **WHEN** the user chooses a project and selects a network resource
- **THEN** the visible topology reflects that project and its relevant infrastructure and the selection opens details above the graph
