# Spec Delta

## ADDED Requirements

### Requirement: Live requests of agents

The live channel SHALL have the read-only topic `agent-requests`. It SHALL publish the ID of the installation, how agents reach instances, the projects of agents with their number, revision, name and state and the agents in them, and the requests that wait for the owner with their ID, kind, agent, project, time and end. A join SHALL reply with the whole present state, and later changes SHALL be pushed. The end of a request SHALL be pushed once.

- Joining SHALL require the owner-local credential of the selected state. A certificate of any scope and every other bearer credential SHALL be refused before anything is read.
- The number SHALL be the one of the project's record in this installation and SHALL NOT be given to another record. A project that is closed and named again as a new record SHALL have another number. The revision SHALL go up when the project is opened, also again, or closed, gets another address, or gets or loses an agent, and SHALL NOT go up for anything else. A request for a project that exists SHALL name its number.
- For a request to open a project, the project SHALL be the name that Macus would give it (`exos-relay` “Names of projects”). This name is made from the address or folder. Nothing else that an agent sent SHALL be on the topic.
- The topic SHALL NOT carry an address or the name of a folder as the agent sent it, a description, the name, image or size of a requested container, a digest, or any sealed content.
- Requests for containers SHALL come from exOS. If exOS does not answer, the topic SHALL say that they are unavailable and why, SHALL NOT present earlier ones as current, and SHALL go on with projects and the requests for them.
- For this topic Macus SHALL read from exOS only while somebody is joined, and once for all subscribers.
- No event on the topic SHALL answer a request.

#### Scenario: Agent asks for a container

- **WHEN** a create of `claude` in `shop` waits for the owner while the app is joined
- **THEN** the app is pushed the ID, the kind, `claude`, `shop` and the times, and nothing of the preview

#### Scenario: Agent asks for a project

- **WHEN** `claude` asks for the project of its folder `My_Shop`, and there is none
- **THEN** the app is pushed the project `my-shop`, and `My_Shop` is in no payload

#### Scenario: Replaced under the same name

- **WHEN** the owner's own project `shop` is closed, and the owner names `shop` again
- **THEN** the topic has `shop` with another number

#### Scenario: Closed and opened again

- **WHEN** a project that Macus made is closed and opened again for the same address
- **THEN** the topic has the same number and a higher revision

#### Scenario: Nothing that the owner agreed to changed

- **WHEN** an opening gets to its end, or a container of the project starts
- **THEN** the revision stays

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
