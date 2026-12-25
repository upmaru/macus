# Spec Delta

## ADDED Requirements

### Requirement: Optional client application

Macus SHALL provide an optional Apple Silicon application built from a pinned Rust and GPUI Kit release of `upmaru/opsmaru-desktop`. Macus SHALL publish the qualified GUI minimum separately and retain macOS 26 support for the headless runtime. The application SHALL be a client only: it MUST NOT use Virtualization.framework, own or supervise the VM, register or control launchd jobs, or be required to install, start or operate the runtime. Launching, quitting or removing the application MUST NOT change runtime, service, credential or workload state.

#### Scenario: Standalone workspace

- **WHEN** the owner opens a local workspace without an Opsmaru account
- **THEN** the shared client presents supported local features and marks missing capabilities unavailable without using sample data or contacting central Opsmaru

#### Scenario: Quit while running

- **WHEN** the application is quit while the runtime is ready and instances are running
- **THEN** the runtime, the server and the instances continue unchanged

#### Scenario: Headless use

- **WHEN** the application has never been built or installed
- **THEN** every `macus` command and standard Incus client works as before

### Requirement: Gateway-only connection

The application SHALL reach the runtime and Incus only through the selected state's published HTTPS gateway, including its live channel, with the published certificate pinned and the same state ownership checks as the CLI. It MUST NOT open the private runtime or Incus Unix sockets, run the `incus` executable or any host VM command, or create or repair state. It MUST NOT run the `macus` executable except for explicit owner-confirmed local actions defined by their own specs (`macus agents sign-in` in `add-agent-provisioning` and `macus policy drafts apply|reject` in `add-policy-drafts`), which run the bundled `macus` over private `control.sock` after LocalAuthentication so no owner-authority route is added to the published gateway. It SHALL serve only state directories of the current user on the local Mac.

#### Scenario: Server not set up

- **WHEN** the selected state directory has no published endpoint
- **THEN** the application reports that Macus is not set up there and names `macus start`, without creating state or starting a service

#### Scenario: Certificate mismatch

- **WHEN** the server presents a certificate other than the published one
- **THEN** the connection is refused and no credential is sent

### Requirement: Application gateway identity

The application SHALL use its own client certificate and owner-private key for native Incus requests, distinct from any other client's. It SHALL enroll that certificate in gateway trust with the `incus` scope only after an explicit owner action in the application, using a single-use enrollment token bound to its certificate, and SHALL revoke a token it could not redeem. It MUST NOT issue a token of any other scope. Before enrollment, and after its certificate is removed from trust, it SHALL make no native Incus request other than the enrollment itself, SHALL join no live topic that carries Incus data, and MUST NOT re-enroll without a new owner action.

#### Scenario: First connection

- **WHEN** the owner chooses to connect the application to workloads
- **THEN** its certificate is added to gateway trust exactly once and instance data becomes available

#### Scenario: Not yet connected

- **WHEN** the application is opened and the owner has not connected it
- **THEN** runtime state and the access log are shown and gateway trust is unchanged

#### Scenario: Revoked

- **WHEN** the owner removes the application's certificate from gateway trust while it is open
- **THEN** instance views stop, the application reports that it is no longer trusted and it does not enroll again by itself

### Requirement: Live updates without polling

The application SHALL receive runtime state, the instance list and instance process and resource data as pushes from the gateway's live channel. It MUST NOT request them on a repeating timer. It SHALL subscribe to a topic only while a view that shows it is visible. When the server is not running it SHALL connect when the server publishes its endpoint, and SHALL retry a published server that refuses with bounded backoff. Data shown while disconnected SHALL be marked as not current.

#### Scenario: Change pushed

- **WHEN** the runtime changes state while the overview is visible
- **THEN** the overview shows the new state without the application having requested it

#### Scenario: View hidden

- **WHEN** the owner leaves an instance's process view
- **THEN** the application leaves that instance's topic

#### Scenario: Server started later

- **WHEN** the application is open while the server is stopped and the server is then started
- **THEN** the application connects when the endpoint is published and shows current state

### Requirement: Runtime overview

The application SHALL show the runtime's state, uptime, Incus version, resources, public endpoint and failure reason as pushed on the live channel's runtime topic. It SHALL distinguish an unreachable server from a reachable server whose runtime is absent, stopped, starting, stopping or failed, and while a start, upgrade or rollback runs it SHALL show that operation and its phase.

#### Scenario: Upgrade in progress

- **WHEN** the runtime is being upgraded while the overview is visible
- **THEN** the overview shows the upgrade and its current phase, does not present the runtime as ready or its Incus figures and instance data as current while Incus is closed to clients, even when the runtime state is still ready, and shows the outcome when the upgrade commits or rolls back

#### Scenario: Runtime failed

- **WHEN** the server is reachable and the runtime reports a failure
- **THEN** the overview shows the failed state and its reason

#### Scenario: Server stopped

- **WHEN** the server cannot be reached
- **THEN** the overview says the server is not running and does not present stale runtime state as current

### Requirement: Instance list

When connected, the application SHALL list containers and virtual machines across projects with their name, project, type, status and image, and SHALL keep the list current from the live channel's instances topic. When that topic is unavailable the list SHALL be marked as not current, and the application MUST NOT substitute polling.

#### Scenario: Instance started elsewhere

- **WHEN** an instance is started with a standard Incus client while the list is visible
- **THEN** the list shows it as running without a manual refresh

#### Scenario: Topic unavailable

- **WHEN** the instances topic reports that it is unavailable
- **THEN** the list is marked as not current with the reason, and updates resume when the topic recovers

### Requirement: Instance process and agent inspection

For a running instance the application SHALL show its processes, addresses and resource use from that instance's live topic. Processes matching the owner's list of agent programs SHALL be shown as agents with their command, working directory, age and resource use. The application SHALL be subscribed only while the view is visible, MUST NOT pass owner-entered text to the instance, and MUST NOT signal or modify a process. When processes cannot be read, the application SHALL show the reason the topic gives.

#### Scenario: Agent running

- **WHEN** the owner opens the processes of an instance in which a listed agent program is running
- **THEN** that process is shown as an agent with its working directory and age, and its child processes are shown under it

#### Scenario: Virtual machine without agent

- **WHEN** the instance is a virtual machine whose Incus agent is not running
- **THEN** the view reports that processes are unavailable and why

#### Scenario: Agent exits

- **WHEN** a listed agent program exits while the view is visible
- **THEN** it leaves the list on the next snapshot without a refresh

### Requirement: Instance terminal

The application SHALL let the owner open an interactive shell in a running instance over the native exec streams, with terminal resizing. A session SHALL start only on an explicit owner action, end when its view closes, and the number of concurrent sessions SHALL be bounded.

#### Scenario: Open shell

- **WHEN** the owner opens a shell in a running container
- **THEN** an interactive terminal is attached and resizing the view resizes the remote terminal

#### Scenario: Session limit

- **WHEN** the owner requests a shell beyond the session limit
- **THEN** the request is refused with an explanation and existing sessions continue

### Requirement: Access log view

The application SHALL show the selected state's gateway access records, newest last. It SHALL read history from the owner-private log files after the same ownership validation as the CLI. While joined to the live channel's access topic it SHALL take new records from that topic; otherwise it SHALL follow the files across rotation. A record received from both SHALL be shown once. It SHALL offer filtering by path, caller, outcome and protocol, including Docker Engine API exchanges. Callers SHALL be named from gateway trust entries of every scope. Memory used for records SHALL be bounded. Records of a newer schema version SHALL be shown from the fields the application knows, and an unknown protocol value SHALL be shown as recorded.

#### Scenario: Docker exchange

- **WHEN** a Docker client uses the gateway while the access log is visible
- **THEN** its record appears with the Docker protocol, its route and its caller named as a Docker client, and filtering by the Docker protocol shows it

#### Scenario: Server stopped

- **WHEN** the access log is opened while the server is not running
- **THEN** the recorded exchanges are shown

#### Scenario: Live record

- **WHEN** a client uses the gateway while the access log is visible
- **THEN** its record appears when the exchange ends

#### Scenario: No duplicate

- **WHEN** a record arrives on the access topic and is also read from the log file
- **THEN** it is shown once

#### Scenario: Unsafe log directory

- **WHEN** the log directory is not owned by the user or is writable by others
- **THEN** the view reports the problem and shows no records

### Requirement: Read-only boundary

Apart from the owner's own input to an instance terminal, explicit owner-confirmed bundled `macus` invocations specified by `add-agent-provisioning` (`macus agents sign-in`) and `add-policy-drafts`, and the application's own enrollment, the application MUST NOT create, start, stop, delete or configure instances or other Incus resources, transfer files, or start, stop, restart, reset, upgrade or reconfigure the runtime or gateway, and MUST NOT issue or revoke credentials for other clients.

#### Scenario: No workload controls

- **WHEN** the owner views a stopped instance
- **THEN** the application offers no control to start it and names the standard Incus client for workload operations

### Requirement: Application acceptance

Unit tests SHALL cover the application's non-UI logic without a running server or VM. Acceptance of the application on real hardware SHALL be opt-in, SHALL use only isolated state directories, and SHALL be recorded apart from unit test success.

#### Scenario: Unit tests only

- **WHEN** only unit tests have passed
- **THEN** the application's hardware acceptance remains incomplete
