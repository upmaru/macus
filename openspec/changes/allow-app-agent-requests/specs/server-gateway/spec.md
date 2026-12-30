# Spec Delta

## ADDED Requirements

### Requirement: Live requests of agents

The live channel SHALL have the read-only topic `agent-requests`. It SHALL publish how agents reach instances, the projects of agents with their state and the agents in them, and the requests that wait for the owner with their ID, kind, agent, project, time and end. A join SHALL reply with the whole present state, and later changes SHALL be pushed. The end of a request SHALL be pushed once.

- Joining SHALL require the owner-local credential of the selected state. A certificate of any scope and every other bearer credential SHALL be refused before anything is read.
- The topic SHALL NOT carry an address, the name of a folder, a description, the name, image or size of a requested container, a digest, or any sealed content.
- Requests for containers SHALL come from exOS. If exOS does not answer, the topic SHALL say that they are unavailable and why, SHALL NOT present earlier ones as current, and SHALL go on with projects and the requests for them.
- For this topic Macus SHALL read from exOS only while somebody is joined, and once for all subscribers.
- No event on the topic SHALL answer a request.

#### Scenario: Agent asks for a container

- **WHEN** a create of `claude` in `shop` waits for the owner while the app is joined
- **THEN** the app is pushed the ID, the kind, `claude`, `shop` and the times, and nothing of the preview

#### Scenario: Agent joins

- **WHEN** an agent, or a client with a trusted certificate and no owner-local credential, joins the topic
- **THEN** the join is refused, and neither the store nor exOS is asked

#### Scenario: exOS stops

- **WHEN** exOS stops while a request for a project and one for a container wait
- **THEN** the topic says that the containers are unavailable, and the request for the project stays

#### Scenario: Nobody joined

- **WHEN** the last subscriber left and the grace period is over
- **THEN** Macus signs nothing as the owner for this topic

#### Scenario: Agents work directly

- **WHEN** a client joins while agents reach instances directly
- **THEN** the reply says `direct`, and has the projects that exist
