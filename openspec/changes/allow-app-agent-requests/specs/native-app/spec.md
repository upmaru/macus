# Spec Delta

## MODIFIED Requirements

### Requirement: Read-only boundary

Apart from the owner's own input to an instance terminal, the application's own enrollment, a start, stop or restart of one instance that the owner confirmed, the creation of one instance that the owner confirmed, and the answers and project changes of this requirement, the application MUST NOT create, start, stop, restart, freeze, resume, snapshot, delete or configure instances or other Incus resources, transfer files, or start, stop, restart, reset, upgrade or reconfigure the runtime or gateway, and MUST NOT issue or revoke credentials for other clients.

Each start, stop or restart SHALL need its own confirmation that names the instance and its project, and SHALL be sent through the public native `/1.0` API with the application's own certificate. A request that the gateway may have accepted MUST NOT be sent again without a new confirmation. The application MUST NOT stop or restart an ephemeral instance, and MUST NOT offer these actions for instances in the `macus-docker` or `macus-containers` project. The `/live` channel SHALL stay read-only.

The application MAY create one instance in the `default` project after the owner confirmed its name, type, size, image and image source on one page. The source MUST be one that is built into the application. The application SHALL send one request for each confirmation through the public native `/1.0` API with its own certificate, and that request MAY also start the new instance. A request that the gateway may have accepted MUST NOT be sent again without a new confirmation. The application MUST NOT approve an image source for any other client.

The application MAY show and answer the waiting requests of agents, and MAY list, open, change and close the projects of agents. It SHALL do so only through the `macus` inside its own bundle, one run for each explicit action of the owner, and never through the gateway or a private socket.
- An approval SHALL name the request and what the owner was shown: the plan of a container, or the revision of a request for a project. A denial SHALL name the request. An answer that may have been accepted MUST NOT be sent again without a new action of the owner. The application MAY run its `macus` once more to ask what became of it.
- Before an approval, before opening a project and before giving a project another agent or address, the application SHALL have macOS confirm the owner with Touch ID or the password. If that is not confirmed or not possible, nothing SHALL be sent.
- The application SHALL read the details of a request only while the owner has that request open, SHALL keep them in memory only, and SHALL discard them when it closes or ends.
- The application MUST NOT turn on automatic approval, and MUST NOT change a normal other than with an approval.

#### Scenario: Confirmed start

- **WHEN** the owner views a stopped instance, chooses to start it and confirms
- **THEN** the application sends one start request for that instance through native `/1.0`

#### Scenario: Not confirmed

- **WHEN** the owner chooses to start, stop or restart an instance and cancels
- **THEN** nothing is changed

#### Scenario: Confirmed creation

- **WHEN** the owner confirms the page that shows the name, type, size, image and image source of a new instance
- **THEN** the application sends one creation request for the `default` project through native `/1.0`, for the instance that the page showed

#### Scenario: Creation not confirmed

- **WHEN** the owner leaves that page without confirming
- **THEN** nothing is created and no image is downloaded

#### Scenario: Answer to a creation lost

- **WHEN** the connection ends after the creation request was sent and before its answer arrived
- **THEN** the application does not send the request again unless the owner confirms a new one

#### Scenario: Image source for agents

- **WHEN** the application has created an instance from its built-in image source
- **THEN** the image sources that agents on `/mcp` may use are the same as before

#### Scenario: No other workload controls

- **WHEN** the owner views any instance
- **THEN** the application offers no control to create, delete, configure or snapshot an instance and names the standard Incus client for those operations

#### Scenario: Ephemeral instance

- **WHEN** the owner asks to stop an ephemeral instance
- **THEN** the application refuses and explains that Incus would delete it

#### Scenario: Instance managed for Docker

- **WHEN** the owner views the Docker engine instance or a native Docker container
- **THEN** the application offers no control to start, stop or restart it

#### Scenario: Live channel

- **WHEN** the application creates, starts, stops or restarts an instance
- **THEN** it sends no event on `/live`, and the change appears there as it does for any other client

#### Scenario: Container approved

- **WHEN** the owner opens a waiting request for a container, approves it and confirms with Touch ID
- **THEN** the application runs its bundled `macus` once for the details and once for the approval, which names the plan that was shown

#### Scenario: Agent let into a project

- **WHEN** the owner opens a request to join a project, approves it and confirms with Touch ID
- **THEN** the approval names the revision of the request that was shown, and no plan

#### Scenario: Touch ID canceled

- **WHEN** the owner presses the approval and cancels the check of macOS
- **THEN** no approval is sent and the request goes on waiting

#### Scenario: Request arrives

- **WHEN** a request of an agent arrives and the owner does nothing
- **THEN** the application may say that it waits, and starts no process and reads no details

#### Scenario: Request changed meanwhile

- **WHEN** the owner approves a request whose revision, or whose normal for a new normal, changed after it was shown
- **THEN** nothing is approved, and the application shows the present request
