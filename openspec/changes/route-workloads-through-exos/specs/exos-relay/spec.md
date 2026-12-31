# Spec Delta

## ADDED Requirements

### Requirement: Private exOS transport

The Swift runtime SHALL serve an owner-only Unix socket at `<state-dir>/exos.sock`, with no TCP listener.
- It SHALL relay each connection as its own stream through the flow-controlled relay to guest vsock port 8446.
- The guest helper SHALL accept that port only from host CID 2 and connect it to `exos-router` at `/run/exos-router/router.sock`.
- The relay MUST NOT parse, rewrite or buffer beyond its window the bytes it carries.
- After a protocol upgrade it SHALL copy bytes in both directions until either side closes, preserving half-close. This covers Incus exec and console WebSockets and Docker attach and exec hijacks.
- Only the Macus server SHALL open `exos.sock`. Clients reach exOS only through the authenticated gateway.

#### Scenario: Exec through the relay

- **WHEN** an authenticated Incus client opens an exec WebSocket on `incus.macus.internal`
- **THEN** the handshake crosses `exos.sock` and vsock 8446 to `exos-router`, and after the upgrade the frames and connection lifetime are preserved byte for byte

#### Scenario: Nested guest peer

- **WHEN** a process in a nested instance connects to vsock port 8446
- **THEN** the guest helper refuses the connection before any byte reaches `exos-router`

#### Scenario: Stalled stream

- **WHEN** one relayed Docker attach stops reading while output is still streaming
- **THEN** other `exos.sock` streams, control requests and health probes continue, and the stalled stream buffers at most one window in each direction

### Requirement: exOS readiness

Runtime health and status SHALL report exOS readiness separately from VM and server readiness, as `ready`, `starting`, `unavailable` or `incompatible`.
- Readiness SHALL come from `exos-router`'s readiness route through `exos.sock`, within a bounded deadline.
- `incompatible` SHALL mean an exOS whose router does not serve the protocol version this Macus requires, and SHALL name `macus runtime upgrade`.
- `starting` SHALL end after a fixed time from the boot, and SHALL NOT be reported again once exOS was ready in that boot. After that, an exOS that does not answer SHALL be `unavailable`.
- A degraded exOS MUST NOT make the outer runtime report not running.
- A degraded exOS MUST NOT block `/runtime` lifecycle operations.

#### Scenario: exOS starting after boot

- **WHEN** the VM is running and `exos-router` has not yet answered its readiness route
- **THEN** status reports the runtime running and exOS `starting`, and `/runtime` operations remain available

#### Scenario: Old appliance

- **WHEN** the guest helper does not serve vsock port 8446
- **THEN** exOS readiness is `incompatible`, status names `macus runtime upgrade`, and no request meant for exOS is sent by another path

### Requirement: No bypass when exOS is unavailable

Once the switchover is complete, Macus SHALL have no path to Incus or a Docker engine that bypasses exOS.
- While exOS is not `ready`, each surface already routed through exOS SHALL report `exos_unavailable` in its own protocol's error shape:
  - native Incus requests: an Incus error response with status 503;
  - Docker requests: a Docker error body with status 503;
  - MCP `execute` for exOS operations: a tool error. Combined `search` SHALL return local results and explicitly report the unavailable exOS source.
- Macus host operations and `/runtime` SHALL keep working.
- Recovery SHALL be appliance-level, through `/runtime`: restart, root upgrade, rollback to a previous root, and backup and restore. No recovery step SHALL require an Incus or Docker connection from the Mac.
- Workloads SHALL keep running while exOS is down.
- Macus MUST NOT retry or replay a request whose bytes reached `exos.sock`.

#### Scenario: exOS crashed

- **WHEN** `exos-router` stops answering and a client lists instances on `incus.macus.internal`
- **THEN** the client receives an Incus error with status 503 and code `exos_unavailable`, and no request reaches Incus by any other path

#### Scenario: Recovery while exOS is down

- **WHEN** exOS fails after a broken exOS release and the owner runs `macus runtime upgrade` or a root rollback
- **THEN** the operation runs through `/runtime` without exOS, preserves Incus data, and workloads that were running are still running afterwards

#### Scenario: Interrupted mutation

- **WHEN** the `exos.sock` stream for a Docker `POST /containers/create` breaks after the request body was sent
- **THEN** Macus returns a failure that says the outcome is unknown and does not send the request again

### Requirement: Signed request assertions

Macus SHALL authenticate callers before forwarding over `exos.sock`, except for the narrowly scoped server peers below and the preview tunnel in `gateway-names`. In both cases Macus authenticates itself to exOS and grants no general client authority.
- Macus SHALL sign each request and channel join under [`gateway-assertions`](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md). Its admission deadline SHALL stay within the caller's remaining budget. For an execution that can wait for the owner, that budget is the time to decide, as "Agreement to changes through exOS" defines.
- A request about the deployment policy, and the owner grants that Macus writes, SHALL name the host ID as their target. The grants in them SHALL name the target that agents use.
- Macus SHALL remove all client-supplied `exos-*` headers and trailers before signing.
- The host Macus signs and sends SHALL be the canonical name of the API the request belongs to, whichever entry point the client used: `incus.<domain>` for native Incus and `docker.<domain>` for Docker, whether the request came on a control name, the gateway port or the Mac Unix socket. Macus SHALL replace the client's `Host` with that name before relaying, so the signed host and the exOS router's choice always agree.
- The gateway public key SHALL be written into the appliance seed, and the private key SHALL stay owner-private on the Mac.
- For an upgrade, the assertion SHALL cover the handshake request. Afterwards the stream's lifetime SHALL be bounded by revocation, not by the deadline.
- Macus SHALL close streams whose bearer credential it revokes within its documented bound.

#### Scenario: Forged assertion from a client

- **WHEN** a client sends its own `exos-assertion` header on a Docker request
- **THEN** Macus discards it and forwards only the assertion it signed for that client's principal

#### Scenario: Host ID and target differ

- **WHEN** the seed gives the host another ID than the target that agents use, and the owner agrees to changes for an agent
- **THEN** exOS takes the owner grants, because the request and the document name the host, and the agent's grants name the target

#### Scenario: Native Incus on the gateway port

- **WHEN** a trusted Incus client requests `GET /1.0/instances` on `127.0.0.1:8443`
- **THEN** Macus signs and sends the request with host `incus.macus.internal`, and the exOS router delivers it to `exos-incus-gateway`

#### Scenario: Docker over the Mac socket

- **WHEN** the docker CLI sends `GET /containers/json` with `Host: docker` over the Mac Unix socket
- **THEN** Macus signs and sends it with host `docker.macus.internal` as the owner principal

#### Scenario: Unauthenticated caller

- **WHEN** a caller with no valid certificate or bearer credential requests `/1.0/instances`
- **THEN** Macus denies it and opens no `exos.sock` stream

#### Scenario: Expired deadline

- **WHEN** a request's remaining budget is spent before Macus can open `exos.sock`
- **THEN** Macus fails it as timed out without sending it

### Requirement: Incus server peers

A peer without a client certificate MAY reach only the exact migration WebSocket and image-copy secret routes defined by the shared Incus gateway. Macus SHALL reject malformed selectors and cluster targets, and sign the request as `macus:incus-peer` with only `incus.native` and no client fingerprint. This principal SHALL have no certificate trust, owner or agent authority. The Incus gateway SHALL restrict it to these routes, verify the secret in constant time against the pending operation and project, and refuse before upgrade or privileged backend access on any mismatch. Admission and access logs SHALL redact secrets before this mode is enabled.

#### Scenario: Migration channel

- **WHEN** a peer presents the channel secret for a running migration in the selected project
- **THEN** the Incus gateway permits only that channel and rejects an exec or console secret or a different project

#### Scenario: Image-copy token

- **WHEN** a peer presents a pending image token for a different fingerprint, project or operation
- **THEN** the Incus gateway refuses without reading or writing the image

### Requirement: Certificate trust decided by exOS

For ordinary TLS clients of `incus.macus.internal` and `docker.macus.internal`, excluding the server peers above, Macus SHALL:
- request a TLS client certificate and prove possession of its key in the handshake;
- put the certificate's SHA-256 fingerprint in the assertion;
- leave trust and enrollment to exOS.

Macus SHALL keep no Incus or Docker client trust store. Enrollment tokens and certificate revocation SHALL be exOS operations that Macus relays for the owner. Bearer credentials for `/runtime`, `/mcp` and `/live` SHALL remain Macus's. Docker requests on the Mac's owner-only Unix socket, the default docker context, SHALL carry the owner principal without a certificate fingerprint.

#### Scenario: Untrusted certificate

- **WHEN** a client presents a certificate exOS has not trusted and requests `/1.0/instances`
- **THEN** Macus forwards the request with the fingerprint, exOS refuses it, and the client receives Incus's untrusted response

#### Scenario: Enrollment through the gateway

- **WHEN** the owner issues an Incus trust token with `macus server trust token issue`
- **THEN** Macus relays the issue request to exOS as the owner principal, and a client that later presents that token is trusted by exOS, not by a Macus store

#### Scenario: Revocation closes streams

- **WHEN** exOS revokes a certificate that has an open exec stream
- **THEN** exOS closes the stream, and Macus propagates the close to the client

### Requirement: Streamed bodies with a signed end record

Macus MUST NOT buffer a whole request body before forwarding it.
- A body that fits within the inline bound SHALL have its digest bound in the assertion.
- A larger or streamed body SHALL be forwarded with chunked framing as it arrives, with a SHA-256 computed in flight. Macus SHALL then end the body with the signed end record defined by `gateway-assertions`.
- A client body that ends early, exceeds its declared length or is interrupted SHALL end the upstream stream without an end record.
- exOS and its providers SHALL stage such a body and commit it only after the end record verifies and matches. A mismatch SHALL leave no change behind.
- After sending any part of a body, Macus SHALL report a missing response, a `502` or a `504` as an unknown outcome and SHALL NOT send the upload again.
- Until signed streamed uploads have been verified through the packaged exOS router and a verifying provider, Macus SHALL refuse a larger or streamed body on an exOS route before sending any of it, and SHALL NOT switch Docker or native Incus to exOS.

#### Scenario: Image import

- **WHEN** a client pushes a 2 GiB image to `/1.0/images` on `incus.macus.internal`
- **THEN** Macus streams it without holding more than its relay window, sends a matching end record, and the image is committed only after exOS verifies them

#### Scenario: Client disconnects mid-upload

- **WHEN** a Docker build context upload stops halfway
- **THEN** Macus ends the upstream stream without an end record, and no build or image results from the partial body

#### Scenario: Reply lost after an upload

- **WHEN** a provider commits an uploaded image and its reply is lost, so that the router answers `502`
- **THEN** Macus reports that the outcome is unknown and does not send the image again

#### Scenario: Large upload before verification

- **WHEN** a request with a 5 MiB body is sent on an exOS route before streamed uploads have been verified
- **THEN** Macus refuses it, and exOS receives nothing

### Requirement: Workload operations through exOS

MCP `search` SHALL return Macus host operations from Macus's own index, together with exOS results from `POST /catalog/search` for the caller's principal and scopes, each labelled with its source.
- Macus SHALL send every search to exOS when it is made and SHALL NOT cache or index exOS catalog results.
- Each source SHALL be searched with the caller's result limit, exOS for at most the 10 results that one of its searches returns. Macus SHALL say when there are more.
- The joined answer SHALL keep the limits of a search on the direct route: 1024 characters for a description and 64 KiB in all. Macus SHALL leave out input schemas first and then results, both from the end, and SHALL mark what it left out. The description of `search` on the exOS route SHALL say how to ask again for it.
- When exOS cannot take a search, because it has no query, a query beyond exOS's limits or a filter that exOS does not know, Macus SHALL NOT send a changed one. It SHALL return the host results and say that exOS was not searched and why. The description of `search` on the exOS route SHALL state exOS's limits.
- Results SHALL be ordered with every host result first, then every exOS result, each source keeping its own index's order. Macus SHALL NOT compare or combine relevance scores across sources.
- Every result SHALL keep its source and operation ID, and `execute` SHALL route by that source.
- `execute` of an exOS operation SHALL be sent to `POST /executions` with the caller's assertion, and SHALL report exOS's state truthfully, including denial, pending approval with its execution ID, and failure.
- An instance read SHALL be submitted once for each call. exOS returns its result only in the answer to the submission. When that answer is lost, or the read ends later, Macus SHALL answer with an error that says that the result was not received, that nothing was changed and that calling again is safe. It SHALL NOT claim a result or submit the read again itself.
- `execute` of a Macus host operation SHALL run locally.
- Macus SHALL NOT index, describe or execute Incus or Docker operations itself.
- Macus MUST NOT retry an execution whose request reached exOS. When the caller repeats a call with the same idempotency key, Macus SHALL send the same dispatch to recover the existing execution, and a changed call under that key SHALL be refused.
- A create SHALL need an idempotency key of 1 to 256 bytes, which `search` SHALL show in the operation's input schema and which Macus SHALL NOT send to exOS. Macus SHALL store the dispatch for the caller's principal, the target and the key before it sends anything, and SHALL send nothing if it cannot. It SHALL NOT store the input or the key. A digest of the input that it stores SHALL be keyed with a secret that is outside the database and that only the owner can read.
- When that secret is missing or another one, a repeated call SHALL send nothing and SHALL say that the outcome is not known. It SHALL NOT become a new request or be called a changed one.
- When a call sent nothing, or exOS refused its first submission, Macus SHALL say so of that call only, and that another call with the key may have been sent. After a lost or refused answer to a repeated call it SHALL say that the outcome is not known, and that the same call finds it out. The two answers below are the exceptions.
- After `execution_forbidden` to a create, Macus SHALL say that nothing was created only if every other delivery of the same dispatch is past the time until which exOS can accept it. Until then it SHALL say that the outcome is not known yet. Macus SHALL store that time before each delivery, and SHALL send nothing if it cannot.
- After `execution_not_readable` to a create, Macus SHALL say that exOS has the request and that it is not known whether the instance was created.
- When a create ends as `not_submitted`, Macus SHALL say that nothing was created and give exOS's reason with a text of its own for each reason. For a stage or a reason that it does not know, it SHALL NOT guess.
- When exOS asks for a project, Macus SHALL say that the call with a project needs a new key.

#### Scenario: Search across both sources

- **WHEN** an agent searches "network" with a limit of 10, Macus's index has 2 matches and exOS returns 10
- **THEN** the result lists the 2 host operations first and then the 10 exOS operations in exOS's order, each labelled with its source, and no host result is dropped to make room

#### Scenario: Catalog change takes effect at once

- **WHEN** exOS withdraws a provider or the caller's scopes change between two searches
- **THEN** the second search reflects it, because Macus asked exOS again instead of answering from a copy

#### Scenario: Search that exOS cannot take

- **WHEN** an agent searches without a query, or with more than 16 words
- **THEN** the result lists the host operations and says that exOS was not searched and why

#### Scenario: Answer to a read lost

- **WHEN** exOS ran a read and its answer does not reach Macus
- **THEN** the agent gets an error that says that the result was not received, that nothing was changed and that calling again is safe. exOS has one submission, and a new call by the agent is a new submission

#### Scenario: Call ends before the execution

- **WHEN** exOS has accepted a read and the call reaches its time limit before the read has ended, also while Macus itself is held up
- **THEN** the answer names the execution and says that it had not ended. Only when exOS's acceptance has not reached Macus does the answer name none, and it then says that the read may have run

#### Scenario: Agent creates an instance

- **WHEN** an agent executes the exOS operation that creates an instance
- **THEN** Macus forwards it to `POST /executions`, exOS enforces policy and journals it, and the tool result is exOS's outcome

#### Scenario: Pending approval

- **WHEN** exOS answers a create with an execution that waits for approval
- **THEN** the tool result reports the pending state and execution ID and does not claim success

#### Scenario: Answer to a create lost

- **WHEN** the answer to a create is lost, the server restarts and the agent repeats the call with the same idempotency key
- **THEN** the agent gets the original execution and its current state, and Incus receives at most one create

#### Scenario: Key used for another request

- **WHEN** an agent uses the idempotency key of an earlier create with another input
- **THEN** Macus refuses the call and sends nothing, and the earlier create is unchanged

#### Scenario: Create that exOS does not allow

- **WHEN** the first delivery of a create is lost on its way, exOS then stops allowing the create, and the agent repeats the call
- **THEN** the answer says that the outcome is not known yet. The same call after the signed deadlines of all earlier deliveries, and the allowance for the clocks, says that nothing was created

#### Scenario: Create that the owner refuses

- **WHEN** the owner denies a create that waits, and the agent repeats the call
- **THEN** the answer has the stage `not_submitted` and the reason `approval_denied`, and says that nothing was created and that another try needs a new idempotency key

#### Scenario: Create that cannot be remembered

- **WHEN** Macus cannot store the dispatch of a new create
- **THEN** exOS receives no submission, and the answer says that this call was not sent and that another one with the key may have been

#### Scenario: Secret of the digests lost

- **WHEN** the secret is deleted or replaced after a create, and the agent repeats the call, also with another input
- **THEN** exOS receives nothing, and the answer says that it is not known whether the instance was created
- **AND** a create with a new key works

#### Scenario: Repeated create refused

- **WHEN** exOS accepted a create, and refuses or does not answer the same call later
- **THEN** the answer says that the outcome is not known, and does not say that nothing was created

#### Scenario: Host operation while exOS is down

- **WHEN** exOS is unavailable and an agent runs `macus_network_status`
- **THEN** the host operation runs locally, and search still returns host operations with exOS results reported unavailable

### Requirement: Scopes signed for agents

On the exOS route Macus SHALL sign, for a caller with a bearer credential on `/mcp`, only the scopes in this table. It SHALL NOT copy the credential's own scopes into an assertion.

| exOS route | Look only | Changes allowed |
| --- | --- | --- |
| `GET /catalog`, `POST /catalog/search` | `incus.read` | `incus.read`, `incus.write` |
| `POST /executions` | `executions.read`, `executions.submit`, `incus.read` | `executions.mutate`, `executions.read`, `executions.submit`, `incus.read`, `incus.write` |
| `GET /executions` and its further pages, `GET /executions/{id}`, its events, and joins of `executions:{id}` and `activity:{target}` | `executions.read` | `executions.read` |
| Any other route or topic | Nothing is sent | Nothing is sent |

- A credential without `incus.read` SHALL get no exOS request at all. Its Macus host operations SHALL depend on its `runtime.*` scopes as before.
- Changes allowed SHALL apply only under "Agreement to changes through exOS". Every other credential with `incus.read` SHALL be look only, whatever else it holds.
- The principal SHALL be the credential's own, `agent:NAME` for an agent client, and SHALL stay the same when its token is replaced.
- The target SHALL be the one this Macus runs. Macus SHALL refuse an input whose `target_id` names another target, without sending a request.
- The owner SHALL be signed as `macus:owner`, only for requests from the control socket, and for what Macus itself has to do without one. That SHALL be only `GET /executions`, `GET /journal` and a join of `activity:{target}` for the live topic `agent-requests`, while a client with the owner-local credential is joined to it, `GET /policy` and `PUT /policy/owner-grants` to give connected agents their reads and to withdraw grants, and `GET /journal` and `GET /journal/checkpoint` for the host ID to check the journal ("Journal checkpoints kept by Macus"). It SHALL NOT add a grant for changes without a request of the owner. No bearer credential SHALL be issued with that principal. `approvals.decide`, `policy.read` and `policy.write` SHALL be signed only for the owner. So SHALL `journal.read`, which shows the executions of every caller, and only for a view shown to the owner or for that check, whose answers nobody sees.
- An operation that exOS does not offer to the caller SHALL be answered as not found, without a submission and without another path. In stage 1 this covers command execution, stop, update, snapshot and delete.

#### Scenario: Look-only agent reads

- **WHEN** a look-only agent executes a read that exOS offers it
- **THEN** Macus signs exactly `executions.read`, `executions.submit` and `incus.read` for `agent:NAME`, and exOS admits the read

#### Scenario: Look-only agent names a write

- **WHEN** a look-only agent executes `incus_instance_create`, which it never saw in `search`
- **THEN** the answer is `not_found` and Incus receives nothing
- **AND** exOS refuses the same submission if it arrives with the look-only scopes

#### Scenario: Command execution in stage 1

- **WHEN** an agent whose token holds `incus.exec` executes `incus_instance_exec` or stops an instance with `incus_instance_state_update`
- **THEN** the answer is `not_found`, and neither exOS, the old executors, native Incus nor Docker runs anything

#### Scenario: Another target

- **WHEN** an agent executes an exOS operation with a `target_id` that is not this Macus's target
- **THEN** Macus refuses it and opens no `exos.sock` stream

#### Scenario: Token named like the owner

- **WHEN** a token was issued with principal `owner` and its holder calls `/mcp`
- **THEN** exOS sees the principal `owner`, which the baseline does not designate, and never `macus:owner`

### Requirement: Agreement to changes through exOS

The server SHALL count route changes, a switch to exOS or a rollback, and SHALL store with each bearer token the count at which it was issued. A token without a stored count SHALL count as issued before the first switch.

- On the exOS route, changes SHALL be allowed only for a token of an active agent client that holds `incus.write` and has the current count. An older token SHALL be look only.
- A route change SHALL NOT add a scope, an operation or a project to any token.
- The owner agrees by issuing a new token with changes allowed after the switch, with `macus mcp client add NAME --allow-changes` or the app, and confirms it as `owner-confirmation` says. Macus SHALL then write owner grants that name that agent, the operations it may ask for and the projects of that agent. It SHALL NOT report that changes are allowed before exOS has activated them.
- An operation that exOS offers later SHALL need a new agreement, also when it uses a scope the agent already has.
- Tokens issued by `macus mcp client` on the exOS route SHALL NOT carry `incus.exec`.
- Every agent grant SHALL cover only the projects that the owner gave to that agent. Opening another one SHALL be possible while agents use exOS, as `add-agent-repo-projects` requires, and SHALL need no new token. The switch SHALL NOT need a project. Closing one is possible at any time, as “Closing a project to agents” in `add-exos-incus-certificate` requires.
- After the switch Macus SHALL write grants for the instance reads for each connected agent in its own projects, without a new agreement.
- Macus SHALL keep everything else in the owner grants as it is, except that an agent whose access ends SHALL be named in none of them.
- Every change SHALL need the owner's approval of its exact plan, or later that of a normal which the owner approved and for which they turned automatic approval on. The signed deadline of a submission SHALL leave the owner up to five minutes and SHALL NOT be cut to the wait of the MCP call.

#### Scenario: Agent with changes allowed before the switch

- **WHEN** `claude` was connected with changes allowed, the route switches, and the agent asks for a create
- **THEN** the answer is `not_found`, reads still work, and `macus mcp client list` says that changes need the owner's agreement again

#### Scenario: Owner agrees again

- **WHEN** the owner then runs `macus mcp client add claude --allow-changes`
- **THEN** exOS activates grants for `agent:claude`, the same token file holds a new token without `incus.exec`, and the agent can ask for a create without a new setup
- **AND** another agent's access is unchanged

#### Scenario: exOS refuses the grants

- **WHEN** exOS refuses the owner grants or does not answer while the owner agrees
- **THEN** the command fails and says what is known, and the agent stays look only
- **AND** Macus takes the grants back if exOS turns out to have them, also after a restart of the server

#### Scenario: Lost answer that exOS can still act on

- **WHEN** the answer to new owner grants is lost and `GET /policy` does not show them
- **THEN** Macus does not send them again and does not count them as refused
- **AND** a later document with a higher revision settles it, because exOS then refuses the lost one

#### Scenario: Owner denies a create

- **WHEN** an agent with changes allowed asks for a create and the owner denies it or lets the time pass
- **THEN** the agent's status reports that it was not submitted, and Incus receives no create

### Requirement: Agent access ends with its token

Macus SHALL sign nothing for a token that is revoked, expired or replaced, and SHALL end its running requests and joins within its documented bound.

- When an agent client is removed, loses changes or has no valid token left, Macus SHALL withdraw its grants from the owner grants and SHALL refuse to relay an approval for its waiting requests.
- If the withdrawal cannot be confirmed, Macus SHALL keep it as outstanding and show it. Until it is confirmed, Macus SHALL sign nothing for that principal and relay no approval for it.
- After an unknown outcome of a policy change, Macus SHALL compare `GET /policy` with what it sent before it sends another document.
- A replacement with the same access SHALL keep waiting requests and the agent's own history.
- An execution that exOS admitted before the end of access MAY finish. Macus SHALL report it to the owner and SHALL NOT present the access as still valid.

#### Scenario: Token replaced while a create waits

- **WHEN** a create waits for approval and the owner replaces the token with changes allowed again
- **THEN** the old token is refused, the new one reads the same execution, and one approval leads to one create

#### Scenario: Changes withdrawn while a create waits

- **WHEN** a create waits for approval and the owner adds the client again without `--allow-changes`
- **THEN** Macus relays no approval for it, exOS holds no create grant for that agent, and Incus receives no create

#### Scenario: Agent removed while exOS is down

- **WHEN** exOS does not answer and the owner removes an agent client
- **THEN** its token is refused at once and the owner sees that the withdrawal is outstanding
- **AND** when exOS is back, Macus withdraws the grants before it signs or relays anything for that name

### Requirement: Seed delivered to the running appliance

Macus SHALL deliver the exOS seed to a running appliance, and SHALL NOT put values of one installation into the shared creation seed.
- The server SHALL build the complete seed from the host ID, domain, target, signing keys and reader key. It SHALL hold public values only.
- The daemon SHALL accept it only on its private socket and pass it to a host-only port of the guest helper that admits only host CID 2. The gateway SHALL NOT publish that route.
- The helper SHALL refuse a seed that exOS would refuse, or that has an unknown field, and SHALL keep the installed one.
- The helper SHALL do nothing for a seed equal to the installed one. Otherwise it SHALL replace the file atomically and restart exOS once.
- Health SHALL report the digest of the installed seed and the ID of its reader key. The server SHALL deliver the seed again when they differ from its own.

#### Scenario: Root replaced by an upgrade

- **WHEN** a runtime upgrade starts a new root that has no seed
- **THEN** Macus delivers the current seed, and exOS seals to the same reader key as before

#### Scenario: Same seed again

- **WHEN** the server restarts and the appliance reports the digest of the current seed
- **THEN** nothing is delivered and exOS is not restarted

#### Scenario: Private value in a seed

- **WHEN** the helper receives a seed with a private key or any other unknown field
- **THEN** it refuses the whole seed, keeps the installed one and does not restart exOS

### Requirement: Host ID of the installation

Macus SHALL generate its exOS host ID itself, as `macus-` and 32 random hex characters, once for each installation, and SHALL keep it in the server's store as a governed record.
- The ID SHALL NOT change and SHALL NOT contain a name of the Mac, its owner or anything they chose.
- Macus SHALL make an ID only for a data disk that the appliance reports to have no host. If the appliance cannot report that, Macus SHALL make nothing and deliver no seed.
- A store without an ID SHALL take the one that the data disk has.
- If the data disk has another host ID than the store, Macus SHALL deliver no seed and no list of agent projects, SHALL change neither, SHALL record nothing that the appliance reports about its list or certificate, and SHALL tell the owner.
- The appliance SHALL keep the host ID with the exOS state on the data disk, from before it makes any of that state, and SHALL NOT change it. It SHALL report a disk without a host differently from a disk whose host it does not know.
- The appliance SHALL refuse a seed for another host than the one of the data disk, and SHALL NOT start exOS with one that is installed already.
- With an installed seed that is damaged or names no valid host the appliance SHALL NOT start exOS either, and SHALL NOT report that the data disk belongs to another host.
- The seed SHALL list both the host ID and the target in `targets`.

#### Scenario: Two starts at once

- **WHEN** two servers start with the same state for the first time, or one stops while it makes the ID
- **THEN** there is one ID with its creation event, and every later start uses it

#### Scenario: New store with an existing data disk

- **WHEN** the store is new and the data disk belongs to a host
- **THEN** Macus uses that host's ID, exOS keeps its policy and history, and the owner is told that the reader key is missing

#### Scenario: New data disk

- **WHEN** the store has an ID and the data disk has no host
- **THEN** Macus delivers the seed with the same host ID and the same reader key

#### Scenario: Data disk of another installation

- **WHEN** the store and the data disk name different hosts
- **THEN** exOS receives nothing, both stay as they are, and the status reports `other_host`

#### Scenario: List of agent projects before the comparison

- **WHEN** the server has not yet compared the host of the data disk, or the appliance cannot name it
- **THEN** Macus sends no list of agent projects and records no report about one

#### Scenario: Project closed while the reader key is lost

- **WHEN** the file of the reader key is missing or damaged, the data disk has this host, and the owner takes a project away
- **THEN** Macus sends the new list of agent projects, and still sends no seed

#### Scenario: Exchanged data disk under an installed seed

- **WHEN** the appliance starts with a seed on its root disk and the data disk belongs to another host
- **THEN** exOS does not start, its state on the data disk is neither mounted nor changed, and the owner is told

#### Scenario: Damaged seed with the right data disk

- **WHEN** the appliance starts, its data disk has a host, and the installed seed is cut off or names no valid host
- **THEN** exOS does not start, its state on the data disk is neither mounted nor changed, and the reason is `mount_failed` and not `other_host`

#### Scenario: Host of the data disk is not known

- **WHEN** the appliance cannot read the pool, or the pool has exOS state without a host
- **THEN** the report has no host ID, which is not the report of a disk without one, and Macus makes and delivers nothing

### Requirement: Reader key for sealed content

Macus SHALL hold the private X-Wing key to which exOS seals journal content.
- It SHALL create the key without the owner's help only when neither its own record nor the appliance names one and the data disk belongs to no host. The complete private key SHALL be on disk and tested before exOS learns the public key.
- The private key SHALL be stored in a file with mode 0600 in a directory with mode 0700, both of the owner. Macus SHALL refuse a link, another owner or mode, an oversized file, an unknown field, a wrong length, and parts that do not match each other or the key ID.
- Neither the key nor any part of its file SHALL appear in a log, an error, an answer or the seed.
- Creating, replacing or losing the key SHALL NOT change the path of any request.
- When the key exOS uses is missing or invalid, Macus SHALL say so in its status and SHALL NOT create another by itself. It SHALL send no search and no submission of an agent to exOS until the owner has decided. Host operations and `/runtime` SHALL keep working.

#### Scenario: First key

- **WHEN** a ready appliance first reports an exOS relay, and neither Macus nor the appliance has a reader key
- **THEN** Macus stores a private key, tests it, delivers its public half, and every path stays as it was

#### Scenario: Stopped before delivery

- **WHEN** the server stops after it stored the private key and before exOS has the public key
- **THEN** the next start delivers the same key and makes no second one

#### Scenario: Private key deleted

- **WHEN** the private key's file is gone and exOS still seals to its public key
- **THEN** status reports `reader_key_missing` and says what can no longer be opened
- **AND** an agent's search returns host operations and says that exOS was not searched, its submission is refused, exOS receives neither, and no new key is made

#### Scenario: Key that only the appliance knows

- **WHEN** the appliance reports a reader key that Macus has no record of, while no replacement waits
- **THEN** Macus records it as the current key, and treats it as missing if its file is not there, also if it has an earlier key

#### Scenario: Unsafe key file

- **WHEN** the key's file can be read by another user, or is a link
- **THEN** Macus refuses it as `unsafe` and does not change it

### Requirement: Reader key replacement

The owner SHALL be able to replace the reader key with a command on the control socket. No bearer credential SHALL be able to.
- Before the change, the command SHALL say that exOS restarts and that requests waiting for approval end, and SHALL ask for confirmation.
- Macus SHALL keep the replaced private key as retired and SHALL open earlier content with it. It SHALL NOT delete a retired key.
- When the current private key is missing or invalid, the command SHALL first refuse and say that everything sealed to it can never be opened again, what that includes and what is not affected. It SHALL continue only with a separate explicit option.
- An interrupted replacement SHALL continue at the next start with the same new key.

#### Scenario: Replaced while the old key exists

- **WHEN** the owner confirms a replacement
- **THEN** new content is sealed to the new key, and content from before still opens with the retired one

#### Scenario: Replaced after a loss

- **WHEN** the owner runs the command while the current private key is missing
- **THEN** it changes nothing and explains the permanent loss. With the explicit option it makes and delivers a new key, and agents can use exOS again

#### Scenario: Stopped during a replacement

- **WHEN** the server stops after the appliance installed the new public key and before Macus recorded that
- **THEN** the next start finds the reported key ID, marks the new key as current and the old one as retired, and makes no third key

### Requirement: Opening sealed content for the owner

Macus SHALL open sealed content only while it answers a request of the owner on the control socket, and in this change only the preview of a request that waits for the owner's decision.
- It SHALL open nothing for an agent, a bearer credential, `/mcp`, `/live` or the gateway port, and SHALL NOT sign `journal.content.read`. The application SHALL get a preview only through the `macus` in its bundle, for the one waiting request that the owner has open.
- Before it shows a preview, it SHALL check the envelope's digest, open it for its own host ID and the entry's content ID, and compare gateway, target, execution, operation, contract version and expiry with the waiting item. If a check fails, it SHALL show nothing of the preview and SHALL relay no approval for it. A denial SHALL stay possible.
- An approval SHALL need the confirmation of a person at the Mac (`owner-confirmation`), and Macus SHALL sign `approvals.decide` for an approval only with one that it has just used. A denial SHALL need none.
- If the access of the agent to a project of this name has ended before, Macus SHALL approve only a request whose journal entry names at least the revision of the owner grants with which exOS confirmed that end. It SHALL NOT approve one whose entry names no revision. A denial SHALL stay possible.
- An approval SHALL carry the `plan_sha256` of the item whose preview was shown. A denial SHALL carry that of the waiting item, also if its preview was not shown or cannot be opened.
- Opened content SHALL exist only in memory for that one answer. It SHALL NOT be stored, cached or written to a log, access log, error, event, telemetry or crash report.
- The CLI SHALL escape control characters in a preview and SHALL name the values that exOS left out.

#### Scenario: Owner looks at a waiting create

- **WHEN** the owner shows a create that waits for approval
- **THEN** the CLI prints its preview, its remaining time and the names of left-out values
- **AND** the database, every log and every error of Macus contain no value of the preview

#### Scenario: Approval without a person

- **WHEN** a process of the owner's account sends an approval to the control socket, and nobody confirmed it
- **THEN** Macus signs no decision and sends nothing to exOS

#### Scenario: Request from before a project was opened again

- **WHEN** a project is closed and opened again while a create of the time before still waits, and the owner approves that create
- **THEN** Macus sends no approval and says that the request is from before, and the owner can deny it

#### Scenario: Request right after a project was opened again

- **WHEN** an agent asks for a create after exOS activated its new grants and before Macus has noted that the access is active
- **THEN** the owner can approve that create

#### Scenario: Preview of another request

- **WHEN** exOS answers with an envelope that belongs to another entry, or whose preview names another execution
- **THEN** the owner sees `content_unreadable`, nothing of the content, and no approval is sent

#### Scenario: Escape sequence in a name

- **WHEN** a preview holds a terminal control sequence
- **THEN** the CLI prints it escaped, and the terminal does not act on it

#### Scenario: Agent asks for sealed content

- **WHEN** an agent or any other bearer credential tries to read sealed content or a preview
- **THEN** Macus sends nothing to exOS and opens nothing

### Requirement: The owner's view of executions

The deployment policy that Macus provides SHALL name `macus:owner` as approver for the operations and projects of agents, and as operator reader for this Mac's target. Both entries SHALL be in the baseline and in every version of the owner grants, also when no agent is left.
- For the list and the feed of executions Macus SHALL sign `approvals.decide` and `journal.read`. For journal entries it SHALL sign `journal.read` alone, and for a preview or a decision `approvals.decide` alone.
- These requests SHALL come only from the control socket, with two exceptions. For the live topic `agent-requests` Macus SHALL sign the list, the feed and journal entries, only while a client with the owner-local credential is joined, and never a preview or a decision. The other is the check of the journal ("Journal checkpoints kept by Macus"), whose answers Macus SHALL NOT show to anyone.
- After a decision Macus SHALL show the stage that exOS reports, with its reason. A recorded approval SHALL NOT be shown as a created instance.

#### Scenario: Outcome after approval

- **WHEN** the owner approves a create and Incus then refuses it
- **THEN** the owner sees that the approval was recorded and that the create was not carried out, with exOS's reason

#### Scenario: Last agent removed

- **WHEN** the owner removes the only agent, and Macus replaces the owner grants
- **THEN** the owner still sees that agent's earlier executions and how they ended

#### Scenario: Owner looks after the decision

- **WHEN** the owner lists executions an hour after a create was approved
- **THEN** the list shows how it ended, although it no longer waits for a decision

### Requirement: Journal checkpoints kept by Macus

Macus SHALL keep the last journal checkpoint that it verified in its own store on the Mac, and SHALL tell the owner when exOS's journal does not continue it.
- While exOS is ready the server SHALL ask for a checkpoint after its own start and then every 15 minutes. It SHALL read all entries from the saved checkpoint, or from the first entry if there is none, through the new one.
- It SHALL replace the saved checkpoint only after it verified the host ID, the signature with the pinned key and every link. Otherwise it SHALL keep the saved one and report `rolled_back`, `diverged`, `incomplete` or `wrong_key`. It SHALL check the key first and report `wrong_key` alone when the key is not the pinned one, whatever the sequence is.
- It SHALL sign these requests as `macus:owner` with `journal.read` alone. It SHALL NOT read sealed content for them, and SHALL NOT store, log or show the entries.
- A failed check SHALL be shown in `macus runtime status` and `macus doctor`, with the reason, the sequence and time of the saved checkpoint and the command to accept another state. It SHALL NOT stop agents, change a grant or change the route.
- When exOS has been ready for an hour without a verified checkpoint, Macus SHALL say so and since when. An exOS that does not answer SHALL NOT be reported as an altered journal.
- Macus SHALL accept another state only when the owner confirms it on the control socket, and only if the chain that exOS has then verifies from its first entry. It SHALL keep the replaced checkpoint with the time and the owner. It SHALL NOT accept one by itself, also not after a rollback of the runtime.
- The appliance SHALL make a signing key when it starts without one, also when the journal already has entries. It SHALL NOT replace one that exists, and SHALL keep the private half. Macus SHALL take the public half from the guest helper over the private channel, and SHALL pin it only when it has neither a pinned key nor a checkpoint for this host ID. Another key SHALL be pinned only with the owner's confirmation, which SHALL accept the key and the state of the journal together, after Macus showed both.
- The policy that Macus provides SHALL name `macus:owner` as operator reader for the host ID too, and SHALL give it no content grant.

#### Scenario: History continues

- **WHEN** exOS has recorded 40 entries since the saved checkpoint and all of them link to it
- **THEN** Macus saves the new checkpoint and shows no warning

#### Scenario: Earlier entry changed

- **WHEN** an entry before the saved checkpoint was changed and the chain after it was calculated again and signed with the pinned key
- **THEN** Macus keeps the saved checkpoint and warns with `diverged`, and agents keep working

#### Scenario: Older data restored

- **WHEN** a runtime rollback restores data with the pinned key in which the journal ends before the saved checkpoint
- **THEN** Macus warns with `rolled_back` until the owner accepts the restored state
- **AND** after that the checks continue from the accepted checkpoint, and the replaced one is still in the store

#### Scenario: Restored journal grows past the saved checkpoint

- **WHEN** the owner did not accept a restored state and its journal, still signed with the pinned key, later passes the saved sequence
- **THEN** Macus warns with `diverged` and does not take the later checkpoint for a continuation

#### Scenario: Entry not shown

- **WHEN** exOS leaves one entry out of its answer or says that entries were removed
- **THEN** the result is `incomplete` and the saved checkpoint stays

#### Scenario: Another signing key

- **WHEN** the appliance reports a key other than the pinned one, and signs a correct chain with it
- **THEN** Macus warns with `wrong_key` and does not pin it without the owner's confirmation

#### Scenario: Journal older than its key

- **WHEN** an image that makes the key starts for the first time on a journal that already has entries, and Macus has no pinned key
- **THEN** Macus pins the new key, checks the chain from the first entry and saves its first checkpoint, and the switch is no longer refused for want of one

#### Scenario: Key lost in the appliance

- **WHEN** the key is gone and the appliance makes another one for the same journal
- **THEN** Macus warns with `wrong_key`, and after the owner confirms the new key the checks continue

#### Scenario: Restored data without the key

- **WHEN** restored data is older than the signing key, so the appliance makes another key and the journal ends before the saved checkpoint
- **THEN** Macus warns with `wrong_key` only
- **AND** one confirmation, which shows both keys and both sequences, pins the new key and accepts the restored state, and no `rolled_back` follows

#### Scenario: Checkpoints withheld

- **WHEN** exOS is ready and answers agents but refuses every checkpoint for an hour
- **THEN** Macus says since when the journal could not be checked

### Requirement: Effective agent access shown

`macus mcp client add` and `list`, and Ready through their JSON output, SHALL show the access an agent has on the current route, not only the scopes of its token.

- Before the switch, the text output SHALL stay as `mcp-bridge` defines it. The JSON output SHALL keep every field and its meaning. Each client SHALL only gain the two fields below, and the list the one after them.
- After the switch it SHALL say in which projects the agent can look at instances, which changes it can ask for and where, that the owner approves each one and for how long, or in which projects a normal can do so, and which of today's operations are unavailable. It SHALL NOT say that Macus does not ask, or that the agent can look at everything.
- It SHALL say when changes need the owner's agreement again, when a withdrawal is outstanding, when exOS does not answer, and when a rollback ended the access. For the first and the last it SHALL give the command to run.
- In the JSON output, `allow_changes` SHALL be `true` only when changes are possible on the current route. `client` SHALL also have `workload_route` (`direct`, `exos` or `none`) and `agreement_needed` (a boolean).
- The JSON output of `list` SHALL always have `workload_route` beside `clients`, also without a client. It SHALL be `direct` or `exos`, as the server says, and null if the server does not say. Null SHALL NOT be shown or read as `direct`.
- While agents use exOS, `client` SHALL also have `projects`, `project_access`, `withdrawal_outstanding` and `exos_answers`. Macus SHALL read the policy for the owner who asks, and SHALL send nothing on the direct route.
- `projects` SHALL be the projects of this agent, and `exos_answers` whether exOS answered for the current route generation. Neither SHALL be shown as access.
- If a route change invalidates the check and another invalidates its one retry, the final exOS rows SHALL set `route_changed` to `true` and `exos_answers` to `false`. Macus SHALL retain any local access failure and ask the owner to run `macus mcp client list` again. It SHALL NOT infer an outage, promise access or advise issuing a token from the discarded answers.
- `project_access` SHALL have one entry for each project of this agent, with `project`, `look` and `create`. `look` and `create` SHALL be `working`, `waiting`, `refused`, `unknown` or `blocked`, and `create` SHALL be null unless changes are allowed. It SHALL be empty for a token that is no longer valid.
- If Macus cannot use its reader key, `access_blocked` SHALL be `reader_key_missing`. For another local check failure it SHALL be `access_unavailable`. Either SHALL turn otherwise `working` access into `blocked` without changing the grants or agreement.
- `look` SHALL be `working` only if the policy that exOS reports as in force allows all three instance reads there by exOS's own rules. A grant that asks for an approval SHALL count against its projects, also when another one allows them. That a search finds an operation SHALL NOT count.
- Access that exOS has not confirmed SHALL be `waiting` while Macus still asks for it, `refused` when exOS does not allow it, and `unknown` when exOS does not say. The text output SHALL name the projects in each state and SHALL say that the agent can do something only where it is `working`.
- `macus mcp client add` SHALL show the access that holds once the earlier token of the client is revoked. `list` SHALL say the same as long as nothing changes. With a server that does not report `project_access`, `macus` SHALL show it as `unknown`.
- While agents use exOS, an agent whose withdrawal is outstanding or whose token is no longer valid SHALL be shown without access to instances, also before the store marks the token as expired.
- `macus mcp client projects` SHALL show the agent projects, and name those that the owner made when names are given. `macus mcp project` SHALL do everything else about them.
- The switch SHALL be refused while `macus` or the pinned app would still show the earlier texts.

#### Scenario: Before the switch

- **WHEN** the owner lists agents while agents still use the direct path
- **THEN** the texts are today's, `workload_route` is `direct` and `agreement_needed` is `false`

#### Scenario: No agent yet

- **WHEN** no agent has access and the owner lists agents with `--json`
- **THEN** `clients` is empty and `workload_route` says which path an agent would use

#### Scenario: Changes allowed after the switch

- **WHEN** the owner allows changes for an agent on the exOS route
- **THEN** the output says that it can ask to create instances in the named projects, that each one needs approval within five minutes, and that it cannot change, stop or delete instances or run commands in them

#### Scenario: Reads not confirmed yet

- **WHEN** the owner adds an agent while agents use exOS, and exOS answers but does not have its grant yet
- **THEN** `add` and `list` say that exOS has not confirmed the access, and `look` is `waiting` in each project
- **AND** it is `working` once the policy of exOS has the grant

#### Scenario: Policy that asks for an approval of reads

- **WHEN** a baseline grant allows the reads in `agents` and `builds`, and another one asks for an approval of a read in `builds`
- **THEN** `look` is `working` for `agents` and `refused` for `builds`, and the text names each project under its state
- **AND** exOS runs the three reads for the agent in `agents` and none in `builds`

#### Scenario: Changes taken away with a new token

- **WHEN** the owner adds an agent that may ask for changes again without them, and exOS does not confirm that the earlier grant is gone
- **THEN** `add` and `list` both say that the agent has no access until exOS confirms it, in text and in JSON
- **AND** both show look only once it has

#### Scenario: Earlier app

- **WHEN** the pinned app has only the earlier texts and the owner starts the switch
- **THEN** Macus refuses it, names the reason and keeps the direct path

### Requirement: Live data from exOS Channels

`/live` SHALL keep its read-only contract and its own access checks.
- Workload topics SHALL relay exOS Phoenix Channels for the caller's principal:
  - `workloads:{target}` for instance lists;
  - `workload:{target}:{project}/{name}` for one instance;
  - `activity:{target}` for activity.
- The `workloads:{target}` and `workload:{target}:{project}/{name}` joins SHALL carry the `workloads.read` scope.
- For `activity:{target}`, Macus SHALL sign a fresh join for the socket's principal and target with `executions.read` and `api_version` set to `"1"` only when authorized for execution reads. exOS decides which events are visible. For executions of exOS itself it checks the current `read_own` grant for the gateway, principal and target. Macus SHALL NOT substitute its own identity or widen the caller's access.
- The runtime topic SHALL remain Macus's.
- Macus SHALL NOT observe Incus itself for `/live`.
- When exOS becomes unavailable, workload topics SHALL report it and resume by resubscribing, without inventing state.
- When exOS answers `activity:{target}` with `activity_gap`, at a join or while joined, Macus SHALL discard what it derived from the topic's earlier events and tell the subscriber to do the same. It SHALL then read a new snapshot and join again after the sequence that the snapshot names, and start over at another gap. It SHALL submit nothing because of a gap, and SHALL NOT present an outcome for an execution that the new snapshot does not contain.
- The view of `activity:{target}` SHALL start from the snapshot of `GET /executions`:
  - Macus SHALL read every page with a fresh assertion, and SHALL show nothing before the last page is read and the topic is joined.
  - It SHALL join exclusively after the sequence that the snapshot names, and SHALL show no later transition twice. It MAY leave one out only when a newer snapshot already shows a later stage of the same execution.
  - On `snapshot_expired` it SHALL discard the pages and start again from the first, a bounded number of times before it reports the topic as unavailable and waits.
  - It SHALL replace the view with a new snapshot at least once in the lifetime of an assertion, because exOS does not announce changed grants.
  - When the topic or its connection is lost, Macus SHALL discard the view and any page already read, and tell the subscriber that exOS is unavailable. It SHALL show nothing until exOS has joined the topic again and a snapshot asked for after that join is complete. It SHALL then show that snapshot with the events after its sequence, and SHALL NOT show the discarded view again.
- `activity:{target}` SHALL exist only while agents use exOS. On the direct route Macus SHALL answer a join as it does for a topic that does not exist, and SHALL send nothing to exOS.
- When the caller's credential is revoked or expires, or agents go back to the direct route, Macus SHALL end the topic and its join at exOS within the bound for active streams.

#### Scenario: Instance list

- **WHEN** the native app subscribes to the instances topic on `/live`
- **THEN** Macus joins `workloads:{target}` with the app principal's assertion and relays its snapshots and updates

#### Scenario: Workload access alone does not authorize activity

- **WHEN** a caller with only `workloads.read` requests activity on the same target
- **THEN** Macus refuses the subscription without signing an execution read or relaying activity

#### Scenario: exOS restarts

- **WHEN** exOS restarts while a client watches an instance
- **THEN** the topic reports that it is unavailable, then resubscribes and sends a fresh snapshot without replaying invented events

#### Scenario: exOS removed activity that a subscriber missed

- **WHEN** a client watches activity up to sequence 40 and exOS answers `activity_gap` with `pruned_through` 60
- **THEN** the client is told to discard the earlier activity, Macus reads a new snapshot, the topic continues with the events after the sequence of that snapshot, and exOS receives no submission

#### Scenario: Activity while the snapshot is read

- **WHEN** an execution ends after exOS has answered the first page of the snapshot and before Macus has joined the topic
- **THEN** the snapshot shows it as running, and its end arrives once as an event

#### Scenario: Snapshot expired

- **WHEN** exOS answers `snapshot_expired` to the second page
- **THEN** Macus discards the first page and starts again, and the client never sees the discarded page

#### Scenario: Access withdrawn during an interruption

- **WHEN** exOS stops showing a caller one of its executions while the connection of `activity:{target}` is lost
- **THEN** the view after the interruption does not contain that execution at any time

#### Scenario: Activity on the direct route

- **WHEN** a client joins `activity:{target}` while agents use the direct route
- **THEN** the join is answered as for a topic that does not exist, and exOS receives no request

### Requirement: Host integration driven by exOS

Published-port forwarding on macOS loopback SHALL follow publication events from exOS's activity feed, and SHALL use the existing guest loopback relay on vsock port 8445.
- Container DNS records and preview names SHALL come from exOS channels.
- Macus SHALL provision the shared-folder path table (Mac path, VirtioFS tag, guest path and read-only flag) to exOS whenever shares change and each time exOS becomes ready, so bind mounts are mapped by exOS.
- A missed event SHALL be repaired by resynchronising from the feed's cursor or a full snapshot.

#### Scenario: Compose publishes a port

- **WHEN** a Compose service publishes port 8080 through `exos-containers-gateway`
- **THEN** exOS emits the publication, and Macus forwards `127.0.0.1:8080` through vsock 8445 without reading Docker or Incus itself

#### Scenario: Shares changed

- **WHEN** the owner adds a share and restarts the runtime
- **THEN** Macus provisions the new path table to exOS before Docker bind mounts under that path are accepted

### Requirement: No workload libraries in Macus

After the switchover:
- The Macus server SHALL depend on neither `opsmaru_incus` nor `opsmaru_containers`.
- It SHALL contain no Incus or Docker client, executor, observer, trust store, coverage inventory or Docker engine implementation.
- `tama_dex` SHALL index only the Macus host operations document.
- The release SHALL be checked so that neither library is present in its lockfile or bundle.

#### Scenario: Release inspection

- **WHEN** the combined release is built after stage 3
- **THEN** its lockfile and bundled applications contain neither `opsmaru_incus` nor `opsmaru_containers`, and the check fails the build if either appears

### Requirement: Staged switchover with acceptance gates

The switchover SHALL happen in three stages, in order:
1. Agent operations and live data.
2. Docker.
3. Native `/1.0`.

Each stage:
- SHALL test the new route through exOS and retain the previous path for explicit rollback. Requests MUST NOT fall back.
- SHALL pass fixture tests.
- SHALL pass explicit opt-in hardware acceptance on isolated state before the old path for that surface is removed.

A failed stage SHALL preserve Incus data and the previous configuration. Rollback SHALL NOT grant agents direct access. A switch or rollback SHALL cover all agents at once and SHALL let running agent requests end, or end them, before the other path accepts any. After a rollback of stage 1 a token issued before it SHALL reach no workload operation on either path until the owner connects that agent again. Fixture results SHALL NOT count as hardware acceptance. A result of the first run on the direct path SHALL NOT count for stage 1, nor the reverse. The switch of stage 1 SHALL be refused until Macus has saved a first verified journal checkpoint.

Only the owner SHALL switch stage 1 or roll it back, on the control socket:
- Macus SHALL refuse the switch before it interrupts a request, and SHALL name everything that is missing. What Macus or exOS cannot do yet SHALL count as missing. A rollback SHALL work without exOS.
- The server SHALL change the route only with the owner's confirmation in the same request. A confirmed rollback SHALL cancel every switch that began before it and has not changed the route. The answer to that switch SHALL say that it was cancelled. The answer to the rollback SHALL say so if the switch already waited, and otherwise that an unfinished switch will not go on. After it agents SHALL stay on the direct path until the owner starts another switch. Otherwise Macus SHALL refuse a change while another one is under way.
- During a change Macus SHALL refuse new agent calls that take either path, and SHALL say that nothing was run. Calls of host operations alone SHALL keep running.
- Macus SHALL change the route only when no admitted call and no work of one is left. A call that it ends SHALL be reported as dispatched, and as possibly in effect if it could change anything.
- If the server stops during a change, agents SHALL be on the earlier path or on the new one, with the count of that path, and no request SHALL be sent again.

#### Scenario: Stage 1 create and recovery

- **WHEN** the agent receives a pending execution ID, the owner approves its exact create plan with `start: true` and the gateway loses the outcome after submission
- **THEN** the gateway recovers status by target and execution ID, with one native create, a running container in `/live` and a workload DNS answer
- **AND** agent exec, stop and delete attempts against the create-only provider and direct writes through legacy paths are refused before any native mutation

#### Scenario: Switch without a checkpoint

- **WHEN** the owner starts the switch of stage 1 and Macus has no verified journal checkpoint
- **THEN** the switch is refused with that reason, and agents stay on the direct path

#### Scenario: Command running at the switch

- **WHEN** the owner switches while an agent's command runs in an instance and another agent sends a request
- **THEN** the other request is refused with nothing run, and the command ends on the direct path, by itself or because Macus ends it and says that it may have taken effect
- **AND** only then do agents use exOS, which never receives either request

#### Scenario: Rollback while a switch still waits

- **WHEN** the owner interrupts the command while a switch waits for a running request, and then asks for the direct path
- **THEN** Macus cancels the switch and says so, and agents stay on the direct path when the running request has ended

#### Scenario: Server stopped during a change

- **WHEN** the server stops while a switch or a rollback waits for a running request
- **THEN** agents are on the earlier path after the restart, and the owner can repeat the command

#### Scenario: Stage 1 rolled back

- **WHEN** the owner rolls stage 1 back while one agent is look only and another waits for an approval
- **THEN** both get no instance operation, their host operations still work, and the waiting create is never sent to the old executors
- **AND** an agent that the owner connects again gets the access and the texts of the direct path

#### Scenario: Stage 1 outage and owner cleanup

- **WHEN** exOS stops while the container runs
- **THEN** workload execution fails closed, host operations remain available, workload topics report unavailability and names dependent on the unreachable feed return `SERVFAIL`
- **AND** after recovery the gateway resubscribes, refreshes snapshots and repairs DNS without replaying the create
- **AND** the owner can then stop and delete the test container through the existing native gateway, with separate lifecycle events and no governed cleanup execution

#### Scenario: Each client joins outage qualification at its cutover

- **WHEN** core is stopped during stage 2 and again during stage 3
- **THEN** Docker returns its 503 error in both stages, and native Incus returns its 503 error in stage 3
- **AND** previously routed surfaces still fail closed, workloads keep running and recovery restores admission without retrying interrupted writes

#### Scenario: Docker stage fails acceptance

- **WHEN** Docker through `exos-containers-gateway` fails hardware acceptance
- **THEN** Docker stays on the in-Macus path, `opsmaru_containers` is not removed, and no workload data is changed by the attempt

### Requirement: Upgrade inventory without an Incus bridge

Runtime upgrade SHALL compare the Incus inventory before and after replacing the root, as it does today.
- It SHALL read the names from a read-only inventory endpoint on the guest helper's host-only port. The endpoint returns project, instance, volume, network and profile names only.
- It SHALL NOT read them through an Incus bridge or exOS.
- The endpoint SHALL accept no other request, and SHALL NOT change any workload.

#### Scenario: Upgrade with exOS down

- **WHEN** exOS is unavailable and the owner upgrades the runtime
- **THEN** the inventory is read from the guest helper before and after, and the comparison reports any missing name as it does today

#### Scenario: Mutation attempt on the inventory endpoint

- **WHEN** a host request other than the inventory read reaches that endpoint
- **THEN** the helper refuses it without contacting Incus
