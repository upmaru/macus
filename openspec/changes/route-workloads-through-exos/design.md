# Design

## Context

**Macus today.** The Swift runtime owns the VM and serves `runtime.sock` and `incus.sock`. `incus.sock` is relayed through the flow-controlled relay to guest vsock 8443, which reaches the Incus Unix socket. The guest helper also serves:
- read-only health on vsock 8444;
- the guest IPv4 loopback relay on vsock 8445, used for published-port forwarding.

The Elixir server is the public gateway on `127.0.0.1:8443` (`add-elixir-server`), and it is also a workload host:

| Area | Modules | Library |
| --- | --- | --- |
| Native `/1.0` proxy, client trust and enrollment | `Macus.Proxy`, `Macus.Proxy.Trust`, `Macus.Proxy.Enrollment`, `Macus.Proxy.AccessLog` | `opsmaru_incus` gateway |
| Docker Engine API, nested and native engines, Compose | `Macus.Docker.*`, `Macus.Gateway.DockerHandler` | `opsmaru_containers` |
| Agent operations | `Macus.Dex.IncusExecutor`, `Macus.Dex.NativeExecutor`, `Macus.MCP.IncusHost` | `opsmaru_incus` operations |
| Live data | `Macus.Live.Instances`, `Macus.Live.Instance`, observers | `opsmaru_incus` events |
| Coverage tooling | `Macus.Incus.Coverage`, `Macus.Incus.Evidence`, `mix macus.incus.coverage`, `mix macus.incus.evidence` | `opsmaru_incus` inventory |

The runtime upgrade also reads Incus inventory names through the relay (`RelayIncusQuery`), so that it can check nothing went missing.

**exOS.** exOS runs inside the appliance as the governed execution host:
- governed Incus providers: upmaru/exos#5;
- the execution journal: upmaru/exos#9;
- gateway-only access, with Phoenix REST and Channels: upmaru/exos#10.

`add-routed-workload-providers` adds the Nix-built `exos-router`, a Caddy with its admin API off, listening on `/run/exos-router/router.sock`. It routes by host to:
- `exos-incus-gateway`: native `/1.0`, with its own trust and enrollment;
- `exos-containers-gateway`: the Docker Engine API from Incus;
- exOS core: catalog, executions, activity, policy, journal, admission and ingress CA routes.

The router admits each request through exOS core's `GET /admission`, which verifies the Macus assertion and journals the request. Providers report outcomes to the journal. `exos-incus` and `exos-caddy` are called by exOS with its own operations. The `-gateway` suffix marks a provider that serves a native protocol to clients through the router.

## Goals and non-goals

**Goals:**
- Macus authenticates, and exOS executes.
- One private transport carries every workload request, under one signed identity statement.
- Macus depends on neither workload library.
- Control and preview traffic get stable HTTPS names.
- Each surface switches over only after hardware acceptance.

**Non-goals:**
- The exOS side: the router, providers, admission, journal and Caddy adapter. That is `add-routed-workload-providers`.
- Browser trust of the root CA.
- LAN names.
- Changing Incus or Docker wire behaviour.
- A break-glass path around exOS.

## Decisions

### 1. One socket, one new vsock port

The Swift daemon serves `exos.sock` and relays each connection through the existing flow-controlled relay to guest vsock 8446. The guest helper connects 8446 to `/run/exos-router/router.sock`.

**Why 8446.** 8443 is the Incus bridge until stage 3, 8444 is health, and 8445 is already the guest loopback relay for published ports. An earlier architecture note named 8445 for exOS, but that port is taken.

**Why the existing relay.** Virtualization.framework services the whole vsock device on one queue, so a non-flow-controlled stream could stall every connection. The flow-controlled relay already solved that.

The relay stays a byte pipe. Assertions and digests are added by the server before the bytes enter it.

**Alternatives considered:**
- *Macus speaks to providers directly.* Rejected: it would bypass exOS admission and the journal.
- *A TCP port on the VM's NAT address.* Rejected: it would expose exOS to the vmnet network and lose the host-CID check.

### 2. No bypass, and appliance-level recovery

**When exOS is down, management is down.** That is the point of governance. A bypass would also need its own trust store, and it would let unjournaled changes through.

**Recovery stays possible without exOS.** Everything that recovers the appliance runs through `/runtime` and the Swift daemon, never through Incus from the Mac: restart, root upgrade, rollback to the previous root, and backups.

**The upgrade inventory check moves to the guest helper.** It is the one Swift use of the Incus bridge, and it needs only names. The guest helper serves those names on a host-only endpoint that accepts exactly one read. This keeps the inventory check working when exOS is the broken component.

**Workloads keep running.** Incus does not depend on exOS.

**Errors.** Each surface keeps its own protocol's error shape with the code `exos_unavailable`:
- Incus: `{"type":"error","error":"exos_unavailable: …","error_code":503}`;
- Docker: `{"message":"exos_unavailable: …"}` with 503;
- MCP: a tool error.

### 3. Assertions

For every forwarded request the server signs under [`gateway-assertions`](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md) (upmaru/exos#12). The same contract governs channel joins, key rotation and body integrity.

**Scope mapping:**

| Macus caller | exOS scopes in the assertion |
| --- | --- |
| Incus client on `incus.macus.internal` or the gateway port | `incus.native` plus the certificate fingerprint |
| Docker client, by TLS certificate or the Mac's Unix socket | `docker.engine`, plus the fingerprint when TLS is used |
| `/live` subscriber on `workloads:{target}` or `workload:{target}:{project}/{name}` | `workloads.read` |
| `/live` subscriber on `activity:{target}` | `executions.read` with `api_version` set to `"1"`. For executions of exOS itself, exOS also requires a current `read_own` grant for the gateway, principal and target. For [operations of a provider](https://github.com/upmaru/exos/blob/91e7f0c000a3b5566ed22e5a76ca8636f7495862/docs/execution-intake.md#reads-of-a-provider) the scope is enough, once the caller has an execution. Before the first one exOS answers `execution_forbidden`. From [its task 2.17](https://github.com/upmaru/exos/blob/91e7f0c000a3b5566ed22e5a76ca8636f7495862/openspec/changes/add-governed-incus-providers/tasks.md) on, a caller that the policy names gets an empty list instead |
| `GET /executions`, the [snapshot](https://github.com/upmaru/exos/blob/91e7f0c000a3b5566ed22e5a76ca8636f7495862/docs/execution-intake.md#read-a-snapshot) of what `activity:{target}` shows | The same |
| MCP caller | a fixed set for each route and access, never the token's own scopes. See [decision 12](#12-what-connected-agents-may-do-after-stage-1) |

**Key distribution.** The public key reaches exOS through the appliance seed. The private key stays owner-private on the Mac. Rotate keys with an overlapping seed as defined by `gateway-assertions`.

**Server peers.** The restricted `macus:incus-peer` identity in `exos-relay` permits the Incus gateway to check migration and image-copy secrets without granting peer certificate trust. Keep this path disabled until secret-bearing queries are redacted from persistent metadata and logs.

**Client trust moves to exOS.** Macus requests a client certificate, proves possession through the TLS handshake and forwards the fingerprint, and exOS decides. That removes `Macus.Proxy.Trust` and enrollment. The migration and image-copy server-peer rules in `server-gateway` move with them, because only the Incus gateway can check those secrets against pending operations.

### 4. Large bodies

**Inline bodies.** Macus binds the exact bytes within the inline limit defined by `gateway-assertions`.

**Larger bodies.** Macus forwards a larger or streamed body with chunked framing as it arrives and hashes it in flight. It ends the body with the signed end record defined by `gateway-assertions`: a fixed 3,365 bytes with the length, the digest and the signature. It never holds more than the relay window.

**Commit on match.** Providers stage the body and commit only after the end record verifies. A broken or short body leaves nothing behind.

**Never sent twice.** After any body byte, a missing response, a `502` or a `504` leaves the outcome unknown: a provider may have committed before its reply was lost. Macus reports that and does not send the upload again.

**Why at the end.** Macus cannot know a streamed body's digest before sending it. Buffering 2 GiB images or build contexts to precompute the digest would cost memory and latency.

**Why not trailers.** Caddy does not pass them on: first [measured with 2.7.5](evidence/task-1.4-exos-client.md), then confirmed with the packaged 2.11.7 in upmaru/exos#73. `gateway-assertions` compares the end record with split trailers and with a second, finalizing request.

**Unavailable until verified.** Macus refuses a body above 4 MiB or of unknown length on an exOS route, before sending any of it, until upmaru/exos#71 has passed with the packaged router and a verifying provider. Docker builds, image loads and image imports need such bodies, so Docker and native Incus do not switch to exOS before then. Their current paths do not change.

### 5. One loopback `:443` listener split by SNI

macOS lets unprivileged processes bind ports below 1024, so the server can listen on `127.0.0.1:443` and `[::1]:443` without root. The split happens before any decryption:
- **Control names** terminate TLS in Macus. Then the existing authentication runs, followed by the assertion and the relay for native Incus and Docker.
- **Registered preview names** use the signed `exos-preview/1` upgrade on the apex ingress context specified by `gateway-names`. Macus waits for the 101 before copying the buffered ClientHello and TLS stream. Ingress Caddy terminates TLS with a certificate under the Macus intermediate.
- **Anything else** gets `unrecognized_name`.

The gateway port and the optional remote listener keep their path routes, so `/runtime`, `/1.0`, `/mcp`, `/live` and the Docker routes keep working without names or the resolver.

**Host must match SNI.** On a control name, a request whose `Host` differs from the SNI name gets `421 Misdirected Request`. Otherwise a client could complete TLS for `incus.macus.internal` and send a Docker request inside it, and the identity Macus checked would not belong to the API the request reached.

**One canonical host per API.** The exOS router routes by host and the assertion signs the host, so Macus always relays native Incus as `incus.<domain>` and Docker as `docker.<domain>`. On the gateway port it picks the name from the path route; on the Mac socket it is always `docker.<domain>`. The client's own `Host`, such as `127.0.0.1:8443` or `docker`, is replaced, never forwarded. The signed host and the router's choice therefore agree whatever entry point the client used.

**Name answers.** The DNS name server from `add-container-dns` answers:
- control names and previews with `127.0.0.1`;
- automatic names with their bridge addresses.

**Precedence.** Reserve control labels and the `default.<domain>` subtree against previews. Other previews take priority over automatic short names. The `<instance>.default.<domain>` alias keeps a shadowed default-project instance reachable.

### 6. One root CA and a constrained intermediate

**The root.** Macus generates a root CA. Its key stays in the login Keychain, or an owner-only file where Keychain access is unavailable to the headless launchd job; the spike in task 1.3 decides which. The root issues long-lived leaf certificates for the control names.

**Leaf rotation.** A leaf is not rotated silently, because Incus pins the leaf presented at `incus remote add`. Rotation is an owner action, and doctor reports pins that no longer match.

**The ingress intermediate.** Macus reads exOS's CSR with `GET /ingress/ca/csr`, signs an intermediate and installs it with `PUT /ingress/ca`. The intermediate carries name constraints:
- permitted: the workload domain;
- excluded: `incus.<domain>`, `docker.<domain>` and other reserved labels.

RFC 5280 constraints match a name and everything under it, so excluding the apex would exclude the whole domain. The apex therefore relies on the SNI split, which never passes a control name to the ingress. The constraints are defence in depth.

Docker contexts get the root CA. Browsers trust it only if the owner chooses to, which is a separate decision.

### 7. exOS drives Macus's host integration

These Macus features stay, and now consume exOS feeds instead of reading Incus and Docker:
- **Port forwarding** follows publication events and still forwards through vsock 8445.
- **Container DNS** records come from `workloads:{target}` and container events.
- **Preview names** come from `exos-caddy` lease events.
- **`/live` workload topics** relay `workloads:{target}`, `workload:{target}:{project}/{name}` and `activity:{target}`.

Macus provisions the shared-folder path table to exOS, so `exos-containers-gateway` can map Mac bind paths to guest paths. Every consumer resynchronises from a cursor or a full snapshot after a gap.

### 8. Staged switchover

The stages are ordered by blast radius and by the exOS work each one needs:

| Stage | Surface | exOS needs | Old path removed after acceptance |
| --- | --- | --- | --- |
| 1 | MCP operations and `/live` workload data, DNS records | exos#5, exos#9, exos#10 and the router | dex Incus and native executors, `Macus.MCP.IncusHost`, `/live` Incus observers |
| 2 | Docker on the gateway port, `docker.macus.internal` and the Mac Unix socket, plus port events and the path table | `exos-containers-gateway` | `Macus.Docker` except forwarding and the context, `opsmaru_containers` |
| 3 | Native `/1.0`, trust and enrollment, `incus.macus.internal` | `exos-incus-gateway` | `Macus.Proxy`, coverage and evidence tooling, `opsmaru_incus`, `incus.sock`, the daemon relay and guest vsock 8443 |

**Names and the CA** land with stage 1 for `macus.internal`. `docker.macus.internal` lands in stage 2, and `incus.macus.internal` in stage 3.

**Previews** follow once exOS ships `exos-caddy` and `add-local-ingress` is reconciled.

**Each stage keeps its old path until acceptance.** Acceptance is explicit opt-in hardware acceptance on isolated state, and it is recorded separately from unit and fixture results.

The stage 1 test starts the container as part of the approved `incus_instance_create` plan (`start: true`). An authorized client observes the running workload through `/live`. The agent cannot use the old executors, native Incus or Docker to recover a missing operation. Keep the old implementation available for an explicit stage rollback only. Never redirect a failed request or grant a governed principal direct access on rollback.

After recovery and feed resynchronization, the owner uses a separate trusted Incus client on the existing gateway port to stop and delete the test container. The journal follower records the lifecycle events and the requester Incus reports. Only stage 3 can prove native request admission through `incus.macus.internal`.

### 9. Requirements in other active changes

Several requirements here supersede text in changes that are not yet archived, so `MODIFIED` deltas cannot target that text yet. This change archives after `add-elixir-server`, `flow-controlled-incus-relay`, `add-docker-engine`, `default-native-compose`, `add-container-dns` and `cache-gateway-trust`. Before it archives, the deltas below are reconciled against the archived text (task 6.4).

| Change and requirement | Superseded by |
| --- | --- |
| `add-elixir-server` `server-gateway` "Public route contract" (shared library inside the server) | `exos-relay` "No workload libraries in Macus" |
| `add-elixir-server` `server-gateway` "Authentication before private transport access" (Macus admits migration and image-copy peers) | `exos-relay` "Certificate trust decided by exOS" |
| `add-elixir-server` `server-gateway` "Single-use certificate enrollment", "Listener-free shared library use" | `exos-relay` "Certificate trust decided by exOS", "No workload libraries in Macus" |
| `add-elixir-server` `mcp-service` "Cassette-namespaced operation sources" (Incus cassettes in Macus) | `exos-relay` "Workload operations through exOS" |
| `add-elixir-server` `client-cli` "Server remote registration" | `gateway-names` "Client trust setup" |
| `add-docker-engine` `docker-engine` engine and native-container requirements | `exos-relay`; exOS `exos-containers-gateway` |
| `cache-gateway-trust` `server-gateway` trust lookup requirements | removed with `Macus.Proxy.Trust` in stage 3 |
| `add-first-run-onboarding` `mcp-bridge` "Access of agent clients" (scopes and texts of the two accesses) and "Agent client output for programs" (meaning of `allow_changes`) | `exos-relay` "Agreement to changes through exOS" and "Effective agent access shown", on the exOS route only |
| `add-container-dns` `container-dns` "Workload names" record sources and precedence | `exos-relay` "Host integration driven by exOS", `gateway-names` "Name precedence and shadowing" |

`incus-transport` and `incus-client` are handled by deltas in this change. The `incus-client` capability is removed entirely.

[Container DNS decision 10](../add-container-dns/design.md) and the [staged DNS rules](../add-container-dns/specs/container-dns/spec.md) record the agreement for task 6.1. Task 6.4 still checks the archived requirements.

### 10. The server is the only exOS client

**Who connects.** Only the Elixir server talks to exOS. It signs each request, calls the exOS REST routes and joins the exOS Channels, then serves the results on its own surfaces. The Swift daemon carries bytes between `exos.sock` and vsock 8446 and never parses them. Macus.app stays a client of the public gateway: it sees exOS data through `/live` and, for the requests and projects of agents that the owner opens, through its bundled `macus`, which asks this server on the control socket ([decision 15](#15-opening-sealed-content)). The app never talks to exOS, and the macOS adapter in `upmaru/opsmaru-desktop` follows the same Channels contract as the Swift reference client. Opsmaru follows the same pattern from its own Elixir server.

**REST: Mint over `exos.sock`.** The server already pins Mint and uses it over the daemon's Unix socket in `Macus.Runtime.Client`. The exOS client uses the same pattern: `Mint.HTTP.connect(:http, {:local, path}, 0, hostname: "macus.internal")`, so the router sees the exOS apex as the host. Mint gives the control this relay needs:
- request bodies are streamed, so the server can hash a large body as it sends it and append the signed end record;
- every request runs on a connection the caller owns, with an explicit deadline;
- nothing retries. A request that may have been sent is reported, never replayed.

Req and Finch were rejected because their pools and retry defaults would have to be disabled to keep those guarantees, and they add dependencies.

**Channels: a small Channels V2 client on `mint_web_socket`.** The server upgrades a Mint connection on `exos.sock` with `Mint.WebSocket` and speaks Phoenix Channels V2 JSON: join with a reply ref, the protocol heartbeat, leave, and reconnect with capped backoff, rejoining from the last delivered cursor in `?after=`. Each join carries its own assertion in the `JOIN` form that exOS defines. The client is the Elixir counterpart of the app's `ChannelClient`.

Slipstream was considered and rejected: it connects only to a host and port taken from a URL, so it cannot reach `exos.sock`. Running exOS on a TCP port instead was rejected in decision 1.

**One supervised connection per channel set.** A process under the server's supervisor owns the exOS socket and its joins, and fans events out to `/live` subscribers. When exOS restarts, the process rejoins and `/live` sends a fresh snapshot (task 2.2). For `activity:{target}` there is one connection for each token, since exOS admits a join only for the identity that opened the socket. The topic is there only while agents use exOS. Its view starts from the snapshot of `GET /executions` and is read again every two minutes, because exOS does not announce that a caller may see less or more.

### 11. Search merges two indexes without comparing scores

Macus's index holds only its host operations after stage 1, and exOS's index holds the provider operations. A search asks both every time: exOS is not cached, so a policy change, a provider activation or withdrawal, or a scope change shows in the next search, and exOS stays the only place that decides what a caller may see.

The two indexes score results independently, so their scores are not comparable. Results are therefore ordered by a fixed rule:
- each source is searched with the caller's limit, exOS for at most the 10 results it returns;
- host results come first, then exOS results, each in its own index's order;
- each result keeps its source and operation ID, and `execute` routes by source;
- the joined answer keeps the limits that each source keeps for itself: 1024 characters for a description and 64 KiB in all. Schemas are left out first, then results, both from the end, so exOS's go before the host's. The answer marks what was left out, and the tool's description on the exOS route says how to ask again.

Host results go first because they are few and always available, and an agent asking about the runtime should not lose them behind workload operations.

**What exOS cannot take.** Macus's search accepts 20 results, 512 bytes, filters by tag and no query at all. [exOS's catalog](https://github.com/upmaru/exos/blob/0d6b4792c8cc80cc857555bb88f33c2ba36e9d6f/docs/catalog.md#search-for-a-contract) needs a query of 1 to 16 words and at most 256 bytes, and has no tags. Macus does not shorten or change such a search. It returns the host results and says that exOS was not searched and why, as it does when exOS does not answer. On the exOS route the `search` tool has one more optional field for this, `unavailable`, and its description states these limits, so that an agent knows them before it searches. The tool definitions of the direct route do not change.

**Reads.** exOS runs a read as a submission to `POST /executions`. It returns the result only in the answer to that request and [does not keep it](https://github.com/upmaru/exos/blob/0d6b4792c8cc80cc857555bb88f33c2ba36e9d6f/openspec/changes/add-governed-incus-providers/specs/governed-provider-execution/spec.md). Asking for the execution later gives only its stage. So a read whose answer is lost cannot be recovered, and one that ends later has no data for the agent. The tool error says so, that nothing was changed and that calling again is safe, so that an agent does not take it for an uncertain write. That call is a new submission. Macus itself never submits twice. A read never waits for approval: exOS refuses one that would need it. `execute` reads `GET /catalog` first, because a submission names the contract version and an operation that is not listed is answered as not found.

**Alternatives considered:**
- *Interleave by score.* Rejected: it would look precise while mixing unrelated scales.
- *Split one limit between the sources.* Rejected: a fixed split would drop relevant host results, or an adaptive one would depend on scores again.
- *Copy the exOS catalog into Macus's index.* Rejected: it would go stale and would make Macus decide what a caller may see.

### 12. What connected agents may do after stage 1

**Status: decided. The owner accepted the four choices marked *Owner choice* on 27 December 2026, by merging [upmaru/macus#148](https://github.com/upmaru/macus/pull/148).** exOS has built or specified what it must provide first, listed below. It has also specified the body of its route for approvals. This closes the design part of [upmaru/macus#146](https://github.com/upmaru/macus/issues/146). Until the switch, nothing changes: today's scopes, texts and direct path stay as they are.

#### Why today's scopes are not enough

An agent client holds `runtime.read` and `incus.read`, and with changes allowed also `incus.write` and `incus.exec`. exOS asks for more, and grants less:

| exOS rule | Effect on an agent |
| --- | --- |
| [Intake](https://github.com/upmaru/exos/blob/2ee300a25653e46ea7b69a5483805a178ec96cc1/docs/execution-intake.md#host-authorization) needs `executions.read` and `executions.submit` for every submission, also for a read | With today's scopes alone, exOS refuses every submission |
| A write also needs `executions.mutate`, which lets the host attach an approval to it | Without it no write can run |
| [Every operation that is not read-only needs an approval](https://github.com/upmaru/exos/blob/2ee300a25653e46ea7b69a5483805a178ec96cc1/docs/capability-dispatch.md#governed-operations), even where the policy asks for none. The requester cannot give it | An agent with changes allowed can only ask |
| [Policy](https://github.com/upmaru/exos/blob/2ee300a25653e46ea7b69a5483805a178ec96cc1/docs/deployment-policy.md) lists exact callers, operations, projects, images and limits, without wildcards. Before exOS launches, its field `projects` is renamed to [`namespaces`](../deliver-exos-baseline/design.md#1-the-baseline-is-made-from-the-store). A governed project must be a restricted Incus project | "Everything" cannot be granted. An agent reaches only the projects that are named |
| The first governed version has one Incus operation, `incus_instance_create` | No instance reads, exec, stop, update, snapshot or delete |

#### Which scopes Macus signs

Macus signs fixed sets for each route and never copies a token's scopes. The `exos-relay` requirement "Scopes signed for agents" has the table. In short:

- **Look only:** `incus.read`, plus `executions.read` and `executions.submit` where the route needs them. `executions.submit` allows nothing by itself: the operation's own scope is checked too, so it carries reads only. `executions.mutate` and `incus.write` are never signed.
- **Changes allowed:** also `incus.write`, and `executions.mutate` on a submission.
- **Never signed for an agent:** `incus.exec`, `incus.delete`, `incus.native` and `incus.native.*`, `docker.engine`, `workloads.read`, `approvals.decide`, `policy.*`, `journal.*`, `ingress.*`, and the scopes of exOS's own operations such as `workspace.*` or `process.*`. Offering one later needs its own mapping and the owner's agreement.

`/live` instance topics need a client certificate today, not a token. That stays, so agents get no `workloads.read`. They follow their own work with `execution_status`.

**Identity.** The principal stays `agent:NAME`, across token replacement too, so an agent finds its earlier executions. A name that the owner removes and uses again finds them as well. The target is the one Macus runs. A `target_id` that names another one is refused without sending anything. The owner is signed as `macus:owner`. No token can carry that name, because `macus server token issue` accepts no colon. The baseline must name `macus:owner` and not `owner`, which a token can carry.

#### Who has to agree again

| Client | After the switch | Agree again? |
| --- | --- | --- |
| Look only, connected before | Look only, in the projects to which the owner adds it. At first none | No. It is less than the owner allowed |
| Changes allowed, connected before | **Look only**, until the owner agrees | **Yes**, for each agent. The owner agreed to other operations, in all projects and without being asked. No project or limit was ever chosen |
| Connected after the switch | What the owner chose, under the new texts | That choice is the agreement |
| A token from `macus server token issue` | At most look only, whatever its scopes are. exOS shows it nothing unless the policy names its principal | It cannot get changes. Its principal is free text that two programs can share, so exOS could not tell who asked |

*Owner choice:* the owner agrees again to each agent that may make changes, once per agent. The owner does this by running `macus mcp client add NAME --allow-changes` or with **Allow changes** on Ready. Both issue a new token to the same file, so the agent needs no new setup.

**How Macus knows.** The server counts route changes, and each token record keeps the count at which it was issued. A token without one counts as issued before the first switch. Changes are possible only with a token of an agent client that holds `incus.write` and has the current count. So an old token can lose authority at a switch and never gain any.

**New tokens on the exOS route leave out `incus.exec`.** When exOS gets command execution later, no token already has it by accident.

#### Projects and reads

- *Owner choice:* **which projects agents may use.** Today they reach all of them. After the switch each agent uses restricted projects of its own, one for each repository. Restricting a project that is in use, such as `default`, can break what runs there. The agent asks, the owner approves, and Macus makes the project, also while agents use exOS: [`add-agent-repo-projects`](../add-agent-repo-projects/design.md). An agent's grant covers only its own projects. The owner can [close one](../add-exos-incus-certificate/design.md#3-closing-a-project-while-requests-run) at any time. *An earlier version of this plan had one project for all agents, named before the switch.*
- *Owner choice:* **wait for reads.** exOS has [specified the three instance reads](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/openspec/changes/add-governed-incus-providers/specs/governed-provider-execution/spec.md) and built them in its Incus provider. Its core does not dispatch them yet. If stage 1 switches with create alone, a look-only agent sees no instance at all, and Ready's first request, "List my Macus instances", fails. So the switch waits until exOS also offers `incus_instance_list`, `incus_instance_get` and `incus_instance_state_get`. Macus must not fill the gap from its own data, because exOS decides what an agent may see.

#### Asking for a change

1. The agent sends `incus_instance_create` with an idempotency key. Macus stores the dispatch before it sends anything.
2. exOS checks the scopes, the policy and the plan, and answers with an execution ID that waits for approval. The tool result says so.
3. The owner sees the plan and approves or denies it. They can also make it [the new normal](../add-agent-repo-projects/design.md#6-what-is-normal-for-an-agent) of this agent in this project. Later, creates inside that normal can run without this step. The decision goes to exOS as `macus:owner` from the control socket, never through `/mcp` or a token.
4. exOS checks everything again and creates the instance once.

**The time to decide is at most five minutes.** exOS fixes the deadline with the first signed request, and 300 seconds is the longest it accepts. So the signed deadline of a submission must not be the 30 seconds of the MCP call. The call returns earlier and the request keeps waiting. A look-only submission has nothing to wait for, so its deadline stays within the call.

**After a lost answer** the agent repeats the call with the same key. Macus then sends the same dispatch, byte for byte, under a new signature, and exOS returns the existing execution. Macus never does this by itself.

**What Macus stores for a key.** One row for the principal, the target and a digest of the key: the operation, its contract version, the dispatch ID, the nonce, a keyed digest of the body and the ID of the secret that made it. The body itself is not stored, because the input of a create may contain passwords. The repeated call brings the input again, Macus builds the body from it and the row, and the digest tells whether it is the same. For that, the body is always written in one form, with sorted keys. The contract version comes from the row, so a repeated call also finds its execution after exOS changed or withdrew the operation. The row never changes and the database refuses to delete it: without it, a repeated call would be a new request. What became of the request is not in it, because only exOS knows that.

**Each delivery is stored too.** exOS answers `403 execution_forbidden` only when it has recorded nothing under the dispatch ID. An earlier delivery that is still on its way can be recorded afterwards, until its own signed deadline. So before each delivery Macus stores a row with the time until which exOS can accept it: the signed deadline, and a minute for the difference between the clocks. If it cannot store the row, it sends nothing. It says that nothing was created only when no other delivery of the dispatch can still be accepted. Otherwise the outcome is not known yet, and the agent repeats the same call some minutes later. These rows never change either and have no state.

**The digest of the body is keyed.** Everything else in the body can be known, and most of it is in the same row. With a plain digest, whoever has a copy of the database could try values for a password until one fits. So it is an HMAC-SHA-256, with 32 random bytes from `STATE/server/dispatch-digest.key`. That file is not in the database, survives a restart and has the file checks of the server's other secrets. If it is missing, Macus makes a new one. If others can reach it or it is damaged, Macus leaves it alone and sends no create. The row names its secret, so after a loss or a change Macus knows that it cannot compare: it sends nothing and says that the outcome is not known. It does not call the request changed, and does not make a new one of it. New keys work with the new secret.

**The digest of the idempotency key is not keyed.** An agent can put anything in its key, so a guessable one can be found from a copy of the database. Macus accepts that. The lookup must work without the secret: with a keyed digest, a lost secret would also hide which keys are used, and every repeated call would look like a new request. The other way out would be to refuse every create of an agent that has older rows, for good. A key gives no access by itself, because it only works with that agent's token. The schema that `search` shows tells agents to put no secret in a key and to derive it from none.

**The rows are kept for good.** exOS does not say how long it knows a dispatch, so there is no age at which deleting one would be safe. A row with its indexes takes about 560 bytes: 100 creates a day are about 20 MB a year, and a million rows are about 560 MB. Each delivery adds a small row to that. Every new key of an agent with changes allowed adds a row, also if exOS then refuses the request, and Macus sets no limit on that. If this ever matters, rows can go once exOS says when it stops accepting a dispatch.

#### Replacing, removing and revoking

- **Same access.** The new token continues under the same principal. Waiting requests stay valid.
- **Less access, removal, revocation or expiry.** Macus stops signing at once and ends running requests and joins within its 5 seconds. It relays no approval for that agent's waiting requests, and withdraws the grant with new owner grants. exOS checks the grant again at admission. A create that exOS had already admitted finishes, and Macus says so.
- **exOS is down meanwhile.** The token still ends at once. Macus records the withdrawal as outstanding and shows it. Until it is confirmed, Macus signs nothing for that principal and relays no approval for it.
- **A lost answer to a policy change.** Macus reads `GET /policy` and compares revision and digest before it sends anything else.

**How Macus writes the grants.** One process makes every policy change, because exOS replaces the whole document at once. It reads the policy, changes only the entries of agents, and sends the result under a higher revision.

- **What is stored.** The store keeps a record of each agent's grant for reads and for changes, with its operations and projects, and one of each document that it sent or saw in exOS, with its revision, digest and state. A token that ends and the withdrawal it causes are written in one transaction.
- **What an entry allows.** An entry is one baseline grant, narrowed to one agent, its projects and the agreed operations. For changes it always asks for an approval, until [automatic approval](../add-agent-repo-projects/design.md#6-what-is-normal-for-an-agent) is on in the project. If the baseline in force does not cover every project of the agent, the agreement is refused. If another baseline is on its way, the command [waits for it](../deliver-exos-baseline/design.md#how-macus-knows-when). When the baseline gets wider, an entry is rewritten only for agents that the owner's confirmation names, as [`deliver-exos-baseline`](../deliver-exos-baseline/design.md#5-more-and-less) says. For reads no agreement is needed, so an agent gets them in each of its projects where the baseline allows all three, also if that is only some of them. A baseline grant that asks for an approval of a read takes that project away, whatever other grants say, because exOS then refuses the read and nobody can approve it. Once the baseline allows reads in more of the agent's projects, Macus writes those entries again.
- **Which target it names.** The policy belongs to the host. So both requests are signed with the host ID as target, and the document names it too. Only its grants name the target that agents use. exOS [refuses anything else](https://github.com/upmaru/exos/blob/3d76c7461fb823b17ed93aa04ce303e17852affa/lib/exos/policy/owner_grants.ex) with `policy_wrong_target`. If the two IDs differ, the seed has to list both as targets.
- **What a lost answer means.** If `GET /policy` shows the document, exOS has it. If not, it can still arrive. So Macus calls it neither made nor refused until exOS has a later revision.
- **A failed agreement issues no token.** The agent keeps the access it had. Only an agent that lost access is stopped until exOS confirms the withdrawal.
- **A rollback withdraws all grants,** because no agent uses them on the direct route. After another switch the reads come back by themselves, and changes need a new agreement.
- **If exOS has lost its policy,** Macus notices within about five minutes, because it also compares grants that need nothing. Then the reads are written again. Changes need a new agreement.

#### Outage and rollback

- **exOS down.** Agents get `exos_unavailable`. Nothing goes to the old executors.
- *Owner choice:* **rollback of the stage.** The route count goes up again, so tokens issued before the rollback reach no instance on either path. The host operations keep working. The owner connects an agent again to give it direct access, under the texts that are true for that path. Waiting exOS requests are never replayed there.
- **Tokens from before a rollback.** For each `/mcp` call the server reads the route, the count and the token from its store together. If the token's count is not the current one, it runs only Macus's own host operations. A call or a batch with any other operation is refused whole, and the answer names the command that connects the agent again. This holds for every bearer token. `search` still describes the operations, so that the agent meets that answer. If the store does not answer, nothing runs.
- **The switch and the rollback** cover all agents at once. Macus first stops admitting agent requests and lets the running ones end or ends them. No request moves from one path to the other.

**How the switch and the rollback run (2.21).** `macus mcp client route` shows the path and what is missing. `route exos --confirm` and `route direct --confirm` change it. Without `--confirm` the command only says what would happen. The server checks the confirmation too, because another command can change the route after this one has looked. The command is not in the help text before the switch is offered.

1. **Conditions.** The switch is refused before any request is interrupted, and the answer names everything that is missing: the connection to exOS, an answer from it, the [baseline](../deliver-exos-baseline/design.md#8-what-the-owner-sees) in force, [grants with each agent's own projects](../add-agent-repo-projects/design.md#8-records), the reader key (2.17, 2.18), exOS's instance reads (2.5), the owner's approvals (2.11), [projects that agents can ask for](../add-agent-repo-projects/design.md#2-asking-for-a-project) (1.5 and 3.1 of that change), a verified checkpoint (2.22), live data and DNS from exOS (2.2, 2.3) and an app with the new texts (2.13). What is not built yet counts as missing on every Macus, so today the switch is always refused. Each of those tasks replaces its entry with a check. A rollback has no conditions, because it is for a stage that failed.
2. **Closing.** One process in the server admits every agent call that takes a path, and reads the route only within that. During a change it admits none: the call gets `not_ready` with the code `route_changing`, and nothing was run. Calls that name only Macus's own host operations take no path and keep running.
3. **Running calls** have 35 seconds, a little more than the 30 seconds of an ordinary call. So only long commands and batches are ended. An ended call says that the operation may have taken effect. Activity topics of agents are ended at once.
4. **Change.** Only when no admitted call and no process of one is left does the route change, in one transaction with its event. Then calls are admitted again, on the new path.

The time between is not stored. If the server stops before the transaction, nothing has changed. After it, the new path holds. A change that has begun goes on if the owner's command is interrupted, and the same command can be repeated: it changes nothing if agents are on that path already. While a change waits, the command shows it.

**After a confirmed rollback agents stay on the direct path** until the owner starts another switch. A rollback cancels a switch that still waits for running calls, and one that is still checking its conditions. The calls that are left go on, and tokens keep their access. The command for the switch says that it was cancelled. The one for the rollback says so if the switch already waited. A switch that is still checking is not known to the server, so then the rollback says that agents are on the direct path already and that an unfinished switch will not go on. A switch does not cancel a rollback, and is refused while one waits.

#### What the owner sees

Today's texts are correct until the switch and must not change before it. The switch waits until both `macus` and the pinned app have the new ones.

The texts after the switch are for access that works. "What counts as access" below has those for every other case.

| | Before the switch | After the switch |
| --- | --- | --- |
| Look only | Look only | Look only. "This agent can look at the instances in these projects: `agents`. It can change nothing. It can see the names of their settings, but not a password stored there." Without a project: "This agent has no project yet and sees nothing." |
| Changes allowed | Changes allowed. "This agent can create, change and stop your containers and virtual machines and run commands in them. Macus does not ask you before each step." | Changes with approval. "This agent can ask to create instances in these projects: `agents`. You approve each one, within 5 minutes. It cannot change, stop or delete instances or run commands in them." Where automatic approval is on: "You are asked only about what goes beyond your normal." |
| Changes allowed, not agreed again | Does not occur | Look only. "Changes need your agreement again", with the command |
| exOS does not answer | Does not occur | "Macus cannot find out now whether this agent can …", and once for all agents "exOS does not answer. Agents cannot use instances until it does." |
| Connected before a rollback | Does not occur | No access to instances. "Connect this agent again to give it access", with the command |

The look-only text says that passwords are not shown because [exOS returns the values](https://github.com/upmaru/exos/blob/0d6b4792c8cc80cc857555bb88f33c2ba36e9d6f/openspec/changes/add-governed-incus-providers/specs/governed-provider-execution/spec.md) of `boot.*`, `image.*`, `limits.*` and `security.*` only. Of every other setting it returns the name. Before the switch an agent reads instances from Incus itself, and there it does see a password that is stored in a setting.

**What counts as access.** The projects that the owner named are only what an agent is meant to reach. That exOS answers proves nothing either. So Macus reads exOS's policy when the owner asks, and applies [exOS's own rules](https://github.com/upmaru/exos/blob/9140a3a75e1d68877e5474e950e0f2fa4abe09e0/lib/exos/policy.ex) to it for each project:

| State | When | Text for a look-only agent |
| --- | --- | --- |
| `working` | The policy in force allows all three reads there | "This agent can look at the instances in these projects: …" |
| `waiting` | It does not yet. Macus asks for it, and the baseline allows it. Also while a newer baseline is on its way, and while the end of an earlier access is outstanding | "exOS has not confirmed yet that this agent can look at …" |
| `refused` | The policy does not allow it and that does not change by itself: the baseline leaves the project out, a grant asks for an approval, the policy is not in force, or exOS did not take the last grants | "exOS does not let this agent look at …" |
| `unknown` | exOS does not answer, or does not show the policy | "Macus cannot find out now whether this agent can look at …" |

- **For creates** the same four states and texts say where an agent with changes allowed can ask: "ask to create instances in these projects". Here the project has to be in a grant of both documents. Whether exOS takes the plan and the owner approves it comes later. Task 2.20 adds that `macus:owner` is an approver there, without which exOS refuses each create.
- **The access in one line** is what works in at least one project. If nothing does, it is "Look only, not confirmed by exOS" or "Changes with approval, not confirmed by exOS", and "No access to instances" if exOS refuses everything.
- **Local prerequisites also limit access.** Macus checks exOS's Incus certificate coverage and whether it can read what exOS records. If the reader key is missing or damaged, `access_blocked` is `reader_key_missing`. A different failure of the local check gives `access_unavailable`. Either turns a would-be `working` into `blocked` and the one line says "No access to instances". The agreement, grants and whether exOS answered stay separate. A working grant does not guarantee that Incus answers. The switch waits for the reads themselves (2.5).
- **One route per answer.** Macus reads the route change count with the agents and checks it again when it assembles their access. The policy and certificate reads run outside both store transactions. A rollback and switch back also change the count. Macus retries once after a change, then shows only local facts for the current route if it changed again.
- **`add` shows the access after it is done.** The earlier token ends in its last step, and with it can go a grant that exOS then has to confirm as gone. So the answer to that step has the access, and the server first waits up to 5 seconds for exOS. `list` right after it says the same.

**Follow-up in `upmaru/opsmaru-desktop`**, under its own change. These texts become wrong at the switch:

| Where | Text |
| --- | --- |
| Ready, **Allow changes** on | "This agent can create, change and stop your containers and virtual machines and run commands in them. Macus does not ask you before each step." |
| Ready, **Allow changes** off | "… the agent can look at everything and change nothing …" |
| Ready, first request | "List my Macus instances", unless exOS offers that read |
| Ready, access and results | "Can make changes", "… can make changes", "It allows changes." |
| Map, agent details | "It can look at every instance and change nothing.", "Its current token can look at every instance and change nothing." and "It can create, change and stop every instance and run commands in them." |
| `docs/overview.md`, `docs/macus.md` and the `add-macus-agent-connection` requirement | The same statements, and that an agent can use any image Macus already holds |

New there: agreement needed again, waiting for approval, exOS does not answer, no access after a rollback, and the four states of access in each project.

The app must also read the access differently. Today it accepts only the two sets of scopes and refuses an answer whose `allow_changes` does not match them. After the switch an earlier token can hold `incus.write` with `allow_changes` `false`, and a new one has no `incus.exec`. `projects` and `exos_answers` promise nothing. Where an agent can look and ask is in `project_access`, and only `working` counts. Before the switch the two new JSON fields do not disturb it.

#### What exOS must provide first

State of exOS `develop` at `2907257`. A row is met when an exOS release has it.

| Needed | Today |
| --- | --- |
| The three instance reads above | Built in the [Incus provider](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/docs/incus-provider.md) and tested against a scripted Incus. Core does not dispatch them yet ([task 2.15](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/openspec/changes/add-governed-incus-providers/tasks.md)) |
| Intake that lets policy decide a governed operation | [Specified](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/openspec/changes/add-governed-incus-providers/specs/governed-provider-execution/spec.md), not built. For reads the policy alone decides (task 2.15). For a create, the host configuration lists the operation without a caller, and the policy, the scopes and an approval decide (task 2.16) |
| Reading its own executions, for each connected agent | [Specified](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/openspec/changes/add-governed-incus-providers/specs/governed-provider-execution/spec.md): for governed executions the signed `executions.read` is enough. Not built (task 2.17). Today the host configuration needs `read_own` for each principal |
| Agents that the owner connects later, without a new baseline or a restart | Built. A baseline grant with [`new_principals`](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/docs/deployment-policy.md#agents-that-the-owner-names-later) for `agent:` lets the owner name each agent in owner grants, which `PUT /policy/owner-grants` replaces while exOS runs |
| The approval route and preview | [Specified](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/openspec/changes/add-governed-incus-providers/specs/governed-provider-execution/spec.md) as `POST /executions/{id}/approvals` with its [body and answers](https://github.com/upmaru/exos/blob/cbb10b881e890306541b27796ce31bcc45aa7dfd/openspec/changes/add-governed-incus-providers/design.md), and not built. Today exOS takes a decision only through its [trusted host adapter](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/docs/capability-dispatch.md#preview-and-approve-a-destructive-operation) |
| `incus.read` and `incus.write` as the scopes the Incus operations declare | The Incus provider uses `incus.read` for the reads and `incus.write` for the create |

**Alternatives considered:**
- *Forward the token's scopes.* Rejected: exOS refuses every submission.
- *Give each existing token the exOS scopes for its access.* Rejected for changes: the owner never chose projects or limits, and an old token would decide for them.
- *End all agent tokens at the switch.* Rejected: a look-only agent loses nothing the owner has to decide about, and it would only have to be connected again.
- *Answer reads from the direct path until exOS has them.* Rejected: that is the bypass this change removes.

### 13. What the daemon reads itself

The daemon carries exOS traffic without reading it. For health and upgrades it makes three reads of its own.

**exOS readiness.** The daemon asks the router through the same relay as every other request, when `/runtime/status` or `/runtime/health` is read. The answer is a field of its own, `exos`, with `state` and `detail`. The runtime's `state`, `last_error` and events do not depend on it.

| Seen by the daemon | `exos.state` |
| --- | --- |
| The guest helper reports no exOS relay, or another relay version | `incompatible`, naming `macus runtime upgrade` |
| The router answers without the protocol this Macus requires | `incompatible`, naming `macus runtime upgrade` |
| No router, no answer within a second, or a `5xx`, in the first two minutes after a boot and before exOS was ready once. Also a runtime that is still starting | `starting` |
| The same later, or a runtime that is neither starting nor ready | `unavailable` |
| `200` with the required protocol | `ready` |

An appliance without a router is not asked, so status takes no longer than today. The two minutes only bound how long a silent exOS is called starting. Nothing waits for them.

**The readiness route.** exOS serves [`GET /ready`](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/docs/router.md#readiness) for the host `localhost`, without an assertion and without a journal entry. The daemon needs neither a signing key nor admission.

- `200` with `{"protocol":"exos-router/1"}` means that core runs and has a usable seed.
- `503` with `exos_unavailable` means that core is stopped, still starting or silent for 500 ms, or that its seed is missing or invalid. exOS does not say which, so neither does Macus.
- Without a router the connection fails.

`200` does not promise that the next request is admitted. A clock that is wrong or a journal that cannot record shows on the request itself. An exOS from before this route refuses the question for its missing assertion and is reported as `incompatible`.

**Inventory names.** The upgrade reads them from the guest helper (`GET /inventory`, vsock 8448). A helper that serves them also reports the exOS relay in its health, so that decides, and an error is never answered by trying the other path. An older appliance, which is the one being replaced, is still read through `RelayIncusQuery` until stage 3. After stage 3 such an appliance can only be upgraded without the comparison, or through an earlier Macus.

**Proposed: running operations.** Before the first inventory, an upgrade waits until Incus runs no background operation. The helper returns names only, so this still goes through `RelayIncusQuery`. That relay ends in stage 3. The smallest replacement is one number beside the names, `"running_tasks": 0`, counted by the helper as `RelayIncusQuery` counts today. It has no names, descriptions or IDs of operations. The daemon would repeat the same read until the number is zero. This needs one more sentence in "Upgrade inventory without an Incus bridge" and must land before 4.6. Asking exOS instead was rejected: the check has to work when exOS is the broken part.

**The private socket path.** Swift's private status names `exos.sock` as `exos_socket`. The server removes it, like `incus_socket`, from every status that it publishes.

### 14. The reader key

**Status: decided. The owner accepted the choices marked *Owner choice* on 28 December 2026, by merging [upmaru/macus#162](https://github.com/upmaru/macus/pull/162).**

exOS seals the arguments, previews and results in its journal to a [reader key](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/docs/gateway-access.md#provision-a-journal-reader-key) that it cannot open itself. Macus holds the private half. **Without a reader key exOS refuses every operation, dry run and catalog search** with `reader_key_unavailable`. So stage 1 needs the key as a whole, not only the approvals of task 2.11.

#### When Macus makes it

The server makes the reader key together with the signing key of decision 3, the first time a ready guest reports an exOS relay. Neither key switches anything. Agents, Docker and `/1.0` stay on their paths.

It makes a reader key only if its store has no record of one, the appliance reports none **and** the data disk belongs to no host yet. In every other case a missing key is an error to report. A new key would hide that the old content is lost.

The order is fixed: write the private key and sync it to disk, load it again and test it with one encapsulation, record it, and only then send the public key to the appliance. exOS therefore never seals to a key that Macus does not have on disk.

#### Which host this is

**Decided by the owner on 30 December 2026: Macus generates the host ID, and nobody types it.** It is `macus-` and 32 random hex characters, made once for an installation and kept in the server's store. The target is `local`, the gateway `macus` and the domain `macus.internal` on every Mac. The seed's `targets` lists the host ID and the target, because requests about the policy and the journal are signed for the host. A name that people choose for their Mac is for display only. It is never an ID and never reaches exOS.

exOS ends its policy with every approval, for good, when its seed names another host. So Macus compares with the data disk before it sends a seed. Health names the disk's host as `exos_seed.host_id`, and `null` for a disk without one:

| Store | Data disk | Macus |
| --- | --- | --- |
| no ID | no host | makes the ID |
| no ID | a host | takes that ID. It is the same host with a new store, and its reader key is reported as missing unless the file is there |
| an ID | the same | goes on |
| an ID | no host | keeps the ID and sends the same seed to the new disk |
| an ID | another host | sends nothing, changes nothing and reports `other_host` |

The [list of agent projects](../add-exos-incus-certificate/design.md) waits for the same comparison. The disk of another installation has its own list and certificate, and Macus must not record them as its own. So Macus asks the appliance for that report, records it and sends a list only after the last check found this host or none on the disk. A seed that exOS refuses for another reason does not stop the list.

**A lost or damaged reader key stops the seed and not the list.** The host comparison has its own result, and the list needs only that, the host ID, the gateway and the signing key. So the owner can still take a project away in the VM while the reader key is lost: taking rights away must not wait for a key that only opens content. This works while the appliance has its seed. A new root has none, so there the certificate covers nothing until the key is back or replaced.

The seed and the list are separate checks, so a disk that is exchanged between them is noticed at the next check of the seed: usually within 30 seconds, and at most five minutes after repeated failures.

**The appliance must be able to say it.** The seed file is on the root disk, so a new root hides whose data disk it has. The host ID is therefore a property of the pool, beside the record of the exOS state ([`keep-exos-state-on-data-disk`](../keep-exos-state-on-data-disk/design.md), decision 3). For an appliance that does not report `host_id`, Macus makes no ID, no key and no seed.

The appliance compares too. exOS starts with the seed on the root disk before Macus has looked at anything, so the step that opens its state refuses a seed for another host. Macus alone would be too late for a data disk that was exchanged.

A key that only the appliance names, for example after an older copy of the store was brought back, becomes the current one in the store. exOS seals to it, so without its file it is missing, even if Macus still has an older key.

#### Where the private key lives

*Owner choice:* **an owner-only file, like the signing key.** `<state-dir>/server/exos-reader/<key ID>.key`, mode 0600, in a directory of mode 0700. The key ID is exOS's: the lowercase hex SHA-256 of the raw public key.

- The [design of the exOS journal](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/openspec/changes/add-execution-journal/design.md#3-seal-content-to-the-reader-key) names the owner's Keychain. It is not yet known whether the headless server job can reach it (task 1.3). A program that runs as the owner can read the file, but it can also read the signing key and ask exOS as the owner. The Keychain for this key alone would protect little.
- If task 1.3 finds the Keychain reachable, both keys can move there under a change of their own.

The file is one JSON object with `version`, `alg` (`X-Wing`), `public_key`, `mlkem768` and `x25519`. It holds the expanded ML-KEM key of 2,400 bytes. OTP makes that form and cannot load a key from the 32-byte X-Wing seed (tried with OTP 28.5.0.10 and 29.1.3).

A load refuses the key unless all of this holds:

- The directory and the file belong to the owner, with the modes above. The file is a regular file, not a link, and at most 8 KiB.
- The object has exactly these fields, and each key has its exact length.
- The public key matches both private parts, and its SHA-256 matches the file name.

An error names the file and one of `missing`, `unsafe` or `invalid`. It never contains bytes of the file.

#### How the public key reaches exOS

The seed ISO cannot carry it. All installations of one user share that ISO, and cloud-init reads it only on the first boot of a root. An installed appliance would never get a key, and a replaced key would never arrive.

So Macus sends the seed to the running appliance:

1. The server builds the complete seed: host ID, domain, target, the signing keys and the `reader` object. All values are public.
2. It gives the seed to the daemon with `PUT /exos/seed` on the private `runtime.sock`. The gateway does not publish this route.
3. The daemon passes the bytes to a new host-only port of the guest helper (proposed: 8449), which admits only CID 2, like the others.
4. The helper checks the seed at least as strictly as exOS does and compares it with the installed one. If they are equal it does nothing. Otherwise it replaces the file atomically and restarts `exos.service`, because systemd hands exOS a copy at each start.
5. Health reports the SHA-256 of the installed seed and the ID of its reader key. The server sends the seed again whenever the reported value differs from its own, for example after an upgrade has replaced the root.

**The helper must change first.** Today it refuses a seed with any field that it does not know, so a `reader` object makes the whole seed invalid, with the signing keys in it. The record `/etc/macus-exos-seed.json`, which nothing writes, goes when this route lands.

#### Replacing it

`macus exos reader-key replace` makes a new key, sends it and marks the old one as retired. The steps are recorded in the server's store as state changes through Eventful, so a stopped server continues where it was. The new key counts as current only when the appliance reports it.

- **Old content stays readable**, because Macus keeps every retired key. exOS keeps sealed content for 30 days by default, and today it removes none because no gateway can acknowledge a removal. Macus never deletes a retired key by itself, and this change adds no command that does. A key is about 5 KB.
- **exOS restarts.** Requests that wait for approval end as `not_submitted` with the reason `restarted`, and agents have to ask again. The command says so and asks before it continues.
- Macus never replaces the key on a schedule. The reason to do it is a key that somebody else may have read. That person can still open copies of the old content that they have.

#### If it is lost

**Whatever exOS sealed to a lost key can never be opened again.** Not by Macus, exOS or its authors. There is no second copy and no recovery.

| Lost for good | Not affected |
| --- | --- |
| What agents sent, the plans the owner approved and the results, for everything sealed to that key | Who asked for which operation, when, and how it ended |
| The previews that wait at that moment, so they cannot be approved | Instances, volumes, networks and images |
| | Everything after a new key |

- **Macus says it when it finds the key missing or invalid**, in `macus runtime status` and `macus doctor`, with the command that makes a new one. The key can be lost without the journal if only the disks are moved to another Mac, or if somebody deletes the file.
- *Owner choice:* **agents stop until the owner has decided.** Without a usable key Macus sends no search and no submission of an agent to exOS. exOS itself would go on, because it knows only the public key, and would write a record that nobody can ever read. The cost: agents cannot use instances until the owner runs one command. Host operations keep working.
- **A replacement without the old key needs a second, explicit confirmation.** `replace` refuses, says what will be lost and names the option `--lose-sealed-content`. If the file can be brought back from a backup of the Mac, that is the better way, and the text says so.
- `docs/server.md` says that a move to another Mac must take the whole state directory, and that Macus's own runtime backups hold the appliance's disks and not this key.

**Alternatives considered:**
- *The key in the creation seed.* Rejected for the reasons above.
- *Make a new key silently when the old one is missing.* Rejected: nobody would learn that the old content is lost.
- *Let exOS or the appliance keep a copy.* Rejected: exOS must not be able to open its journal.
- *Print a recovery key for the owner.* Not now. It is another secret to protect, for content that is kept for about a month.

### 15. Opening sealed content

The server opens `exos-seal/1` with X-Wing as [`adopt-post-quantum-crypto`](../adopt-post-quantum-crypto/design.md) decision 6 defines. This section says for whom.

| Content | Who gets it | When |
| --- | --- | --- |
| The preview of a create that waits for the owner's decision | The owner, on the control socket. The command may come from a terminal or from the bundled `macus` of the app, while the owner has this request open ([`allow-app-agent-requests`](../allow-app-agent-requests/design.md#5-the-details-in-the-app)) | Stage 1, with task 2.11 |
| What an agent sent, or the result of an execution that has ended | The owner, on the control socket | Later, under a change of its own |
| Anything sealed | An agent, any bearer token, `/mcp`, `/live`, the gateway port | Never in this change |

*Owner choice:* **stage 1 opens only the waiting previews.** That is all the owner needs to decide. Everything else would need the [content grant](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/docs/execution-intake.md#read-the-journal), which only the host configuration of exOS can give, and it can show passwords that an agent sent. How a create ended is visible without it (decision 16).

**One request, one opening.** Macus opens content only while it answers the owner's request for exactly that item:

1. Read the content at the item's sequence, signed as `macus:owner` with `approvals.decide`.
2. Check the envelope against `content_sha256`, and choose the private key by the key ID in the entry. A retired key counts too.
3. Open it with the context `journal/<host ID>/<content ID>`, from Macus's own host ID.
4. Compare the preview with the waiting item: gateway, target, execution, operation, contract version and expiry. If one differs, show nothing and offer no approval. The owner can still deny.
5. Show it. An approval then needs a [person at the Mac](../allow-app-agent-requests/design.md#9-the-owners-confirmation) and carries the `plan_sha256` of that same item. Macus cannot recompute that digest, because it is keyed in exOS.

**Opened content exists only in memory, for that one answer.** It is not written to the store, a cache, a log, the access log, an error, telemetry or a crash report. The process that holds it is marked as sensitive, and the answer has `Cache-Control: no-store`. Content that does not open gives one error, `content_unreadable`, whatever the cause. A private key that is gone gives `reader_key_missing`, and content that exOS has removed gives `content_removed`.

**The preview comes from an agent.** The CLI shows control characters escaped, so a name cannot rewrite what the owner sees on the terminal. It also names the values that exOS left out of the preview.

**Alternatives considered:**
- *Give an agent the lost result of its own read.* exOS would allow it. Rejected: calling the read again is safe and simpler, and no agent then has a way to opened content.
- *Keep opened previews for a history.* Rejected: it would undo the sealing. exOS keeps them sealed.
- *Open in Swift with CryptoKit.* See the choice in `adopt-post-quantum-crypto` decision 6.

### 16. What the owner may see and decide in exOS

exOS shows a waiting request to an approver, but only while they can decide it. After the decision it disappears from the approver's view, so an approver alone never learns how the create ended. **The policy therefore names `macus:owner` twice:**

- in `approvers`, for the create and every agent project;
- in `operator_readers`, for this Mac's target.

exOS counts a name only if every active document has it. So both entries stand in the baseline **and** in the owner grants. Macus writes them with every new version of the owner grants, also when it removes the last agent. Otherwise the owner would no longer see how earlier requests ended.

The policy is enough for both. No host configuration of exOS is needed, once exOS has built [its plan for approvals](https://github.com/upmaru/exos/pull/96).

Macus signs these scopes as `macus:owner`, only for a request on the control socket, for the reads of the [live topic of the owner](../allow-app-agent-requests/design.md#4-the-topic-agent-requests), or for the few requests of the server itself that `exos-relay` "Scopes signed for agents" names:

| Request to exOS | Signed scopes | Shows |
| --- | --- | --- |
| `GET /executions`, `GET /activity`, a join of `activity:{target}` | `approvals.decide`, `journal.read` | What waits, what runs, and how each execution ended, with its `reason` |
| `GET /journal` | `journal.read` | The cause that an agent is not told, such as `no_approver` |
| `GET /journal/{sequence}/content` of a waiting request | `approvals.decide` | The sealed preview (decision 15) |
| `POST /executions/{id}/approvals`. To approve only after [the owner's confirmation](../allow-app-agent-requests/design.md#9-the-owners-confirmation) | `approvals.decide` | Whether the decision was recorded |
| `GET /policy` | `policy.read` | The active policy |
| `PUT /policy/owner-grants` | `policy.write` | |
| `GET /journal`, `GET /journal/checkpoint` for the host ID, by the server itself | `journal.read` | Nothing. It only checks the history (decision 18) |
| Anything else | Nothing is sent | |

- `journal.content.read` is never signed in this change.
- A decision that was recorded does not mean that the create worked. After it the CLI follows the execution for a short time and then shows its stage: running, succeeded, failed, not submitted with the reason, or not known.
- An agent sees its own executions with `executions.read`, as decision 12 says. It never gets a scope from this table.

### 17. What waits for what

| Step | Waits for | What waits for it |
| --- | --- | --- |
| A. A `tama_mcp` release that works on OTP 28 (`adopt-post-quantum-crypto` 2.3) | The owner's release | B |
| B. The runtime upgrade (`adopt-post-quantum-crypto` 2.1, 2.2, 2.4 and 2.5) | A | C |
| C. X-Wing and `exos-seal/1` (`adopt-post-quantum-crypto` 3.3) | B | D, F |
| D. The reader key (2.17, 2.18) | C, and E to deliver it | Any search, read or create on a real exOS: 2.6, 2.14 and the switch |
| E. Sending the seed to the appliance (2.16) | Nothing | D, and any signed request to a real exOS |
| F. Opening previews (2.19) | D, and the approval plan of exOS accepted | H |
| G. The owner in the policy (2.20) | The approval plan of exOS accepted, and 2.10, which writes the owner grants | H |
| H. The owner's decisions (2.11) | F, G | 2.6, 2.14 and the switch |
| I. Journal checkpoints (2.22) | E, G, the exOS state on the data disk, and three changes in exOS (decision 18) | The switch. 2.14 tests it |

**What does not wait:** creates with fixtures (2.1), the rest of 2.10, 2.12, and `/live` with fixtures (2.2). E can start now, beside A and B. No step switches a path. Only the switch itself does, after 2.6 and 2.14.

### 18. Checkpoints of the journal

**Status: decided. The owner accepted the four choices marked *Owner choice* on 28 December 2026, by merging [upmaru/macus#170](https://github.com/upmaru/macus/pull/170).**

The journal says what agents asked for and what was done. It lies in the appliance, so whoever controls the appliance could rewrite it. exOS chains its entries by hash and [signs a checkpoint](https://github.com/upmaru/exos/blob/94ac48f52ed40a37d4423834c69d8ade8a753931/openspec/changes/add-execution-journal/design.md#4-make-the-journal-tamper-evident): the host ID, the latest sequence and the hash there. That protects nothing unless somebody outside keeps the last checkpoint. exOS gives this task to Macus (task 6.1 of its `add-execution-journal`), and until now no task here covered it.

#### What Macus checks

Every 15 minutes while exOS is ready, and once after the server starts, the server:

1. asks for a new checkpoint;
2. reads all entries after its saved checkpoint, up to the new one. The first time it starts at the first entry;
3. checks the host ID, the signature, and every link from the saved hash to the new one;
4. saves the new checkpoint in its own store on the Mac, and only if all of this holds.

It keeps the checkpoint and not the entries. It reads their metadata, never sealed content, and shows and logs none of it.

Each request adds entries to the journal, so 15 minutes is a compromise. Entries that disappear before the next check are not noticed.

| Result | Meaning |
| --- | --- |
| `verified` | The history up to the new checkpoint continues the saved one |
| `rolled_back` | exOS names an earlier sequence than the saved one |
| `diverged` | The saved entry, or a link after it, has another hash |
| `incomplete` | Entries between the two are missing or not shown |
| `wrong_key` | The checkpoint does not verify with the pinned key, or the appliance reports another key |

Macus checks the key first. With another key it reports only `wrong_key`, because a checkpoint that the pinned key did not sign says nothing reliable about the sequence.

An exOS that does not answer is not a failed check. But an exOS that never gives a checkpoint must not stay unnoticed. So when it has been ready for an hour without a successful check, Macus says that and since when.

**What a verified journal does not prove.** A compromised exOS can still write false entries or leave some out. Programs that run as the owner on the Mac can change the saved checkpoint. The check only shows that history which Macus has seen was not changed later.

#### When a check fails

*Owner choice:* **Macus only warns. Agents keep working.** The warning stands in `macus runtime status` and `macus doctor`, with the reason, the sequence and time of the saved checkpoint, and the command below.

- The saved checkpoint stays. No later check replaces it, also not one that exOS signs correctly.
- The reason to warn only: a rollback of the runtime that restores older data gives the same result as an attack. Stopping agents would add little, because exOS still decides each request by its policy, and the owner can remove agents or roll back.

**Accepting an older state.** `macus exos journal accept` is for an owner who restored one:

- It shows the saved checkpoint, what exOS has now and the reason, and says that changes to the history before this moment can no longer be noticed. It needs a confirmation, and `--json` needs an explicit option instead.
- It checks the chain that exOS has now from its first entry. Each entry has a field `namespace` that the hash covers, also when it is empty. For Macus it is the name of the project. A page for one namespace proves nothing and is refused. If that fails, it accepts nothing.
- Then it saves the new checkpoint. The replaced one stays in the store, with the time and the owner who accepted it, as state changes through Eventful.
- Macus never accepts by itself, also not after its own `macus runtime upgrade --rollback`. That command says that the warning will come and names this one.
- For `wrong_key` it also shows the ID of both keys, and pins the new one only with this confirmation. The same confirmation accepts the state of the journal, so restored data that is older than the key needs one step and not two.

#### The key that signs checkpoints

exOS signs with an ML-DSA-65 host key that [somebody must provision](https://github.com/upmaru/exos/blob/94ac48f52ed40a37d4423834c69d8ade8a753931/openspec/changes/add-execution-journal/implementation.md). Without one it gives no checkpoint. No image does this today.

*Owner choice:* **the appliance makes the key, and Macus pins its public half.**

1. The exOS image makes the key before exOS starts, whenever there is none. It never replaces one. A journal that is older than its key is no problem: the first check reads it from its first entry.
2. The private half stays beside the journal on the data disk, so an upgrade or a restore moves both together. No interface gives it out. But the data disk and its backups are files of the owner on the Mac and contain it, so a program that runs as the owner can read it.
3. The guest helper reports the raw public key in its health, over the private channel that admits only the Mac.
4. The server pins it when it has no pin and no checkpoint for this host ID. From then on another key is `wrong_key`, never a new pin. So a key that was lost and made again gives a warning, and the owner confirms the new one with `macus exos journal accept`.

The first pin trusts the appliance at that moment. Macus has just started it from a verified image, and no agent uses it yet.

**Alternatives considered:**
- *Macus makes the key and sends it with the seed.* Rejected: the seed has public values only (decision 14), and the Mac would then hold a key that can sign a false history.
- *Take the public key from exOS's own answers.* Rejected: whoever replaces exOS could replace the key in the same step.
- *Sign checkpoints with the gateway's key.* Rejected: that key proves what Macus asked for, not what exOS recorded.
- *Stop agents when a check fails.* Rejected above.

#### What has to exist first

| Where | What | Today |
| --- | --- | --- |
| exOS | *Owner choice:* a reader whom the policy names in `operator_readers` **for the host ID** can read `GET /journal/checkpoint` and every entry of the journal, the host's own included | Only the host configuration can allow it. [A reader whom only the policy names](https://github.com/upmaru/exos/blob/94ac48f52ed40a37d4423834c69d8ade8a753931/lib/exos/journal/visibility.ex) sees the entries of the target and not those of the host. The checkpoint alone would not be enough: a chain with gaps cannot be verified |
| exOS image | It makes the key and gives exOS its path | Nothing makes one. Planned in [`keep-exos-state-on-data-disk`](../keep-exos-state-on-data-disk/design.md) |
| exOS image and Macus's guest scripts | The exOS state (`/var/lib/exos`) and the key are on the data disk | They would be on the root disk, which every runtime upgrade replaces. The journal would be lost, and each upgrade would look like an attack. Planned in [`keep-exos-state-on-data-disk`](../keep-exos-state-on-data-disk/design.md) |

*Owner choice:* **the switch waits for the first verified checkpoint**, and so for every row of this table. That can delay the switch. The reason: the first checkpoint protects only what comes after it, and the pinned key can be trusted because no agent has used the appliance yet. Both hold only if the checkpoint comes before the agents.

The alternative is to switch first and add checkpoints after. Agents would move to exOS sooner, but a change to their first entries could never be noticed, and the first pin would trust an appliance that agents already use.

`macus:owner` is therefore named in `operator_readers` twice, for the target and for the host ID, in the baseline and in the owner grants (decision 16). It gets no content grant.

**Not in this change:** agreeing that exOS removes old entries. exOS removes none without a signed acknowledgement from Macus, so the journal keeps all of them until a later change. If exOS says that entries were removed, the result is `incomplete`.

## Risks and trade-offs

- **exOS is a single point of management failure.** This is accepted by design. Readiness, the `exos_unavailable` errors and `/runtime` recovery keep it diagnosable and recoverable, and workloads keep running.
- **One more hop for every request.** The router and admission add latency. Stage acceptance measures exec, file transfer, image import and Docker build against today's path.
- **Port 443 already held** by another local server. Names report unavailable and the gateway port still works.
- **Leaf pinning by Incus.** Rotation breaks pins. Leaves are long-lived, rotated only explicitly, and doctor reports pins that no longer match.
- **Name constraints cannot exclude the apex.** The SNI split covers it. Clients that ignore name constraints get only the SNI protection.
- **A lost reader key** makes the sealed part of the journal unreadable for good. Macus reports it, never hides it with a new key, and keeps retired keys (decision 14).
- **A warning nobody reads.** A failed check of the journal does not stop agents (decision 18). An owner who never looks at the status does not learn of it.
- **Cross-repository ordering.** Each stage depends on exOS work landing first. Stages are gated by exOS readiness reporting a protocol version, so an older appliance reports `incompatible` instead of failing obscurely.

## Migration

- **Stage 1** narrows the agent catalog to operations available through exOS for the target and Macus host operations. Agents connected before keep at most look only until the owner agrees to changes again (decision 12). Command execution returns with governed instance access. Agent stop and delete require separate governed contracts. The owner's native clients retain their existing paths until their respective cutovers.
- **Stage 2** moves Docker to exOS and removes the in-Macus engine only after Docker acceptance.
- **Stage 3** keeps the gateway port's `/1.0` working. Existing gateway-trusted Incus certificates are exported to exOS trust once, as the owner principal, before `Macus.Proxy.Trust` is removed. The owner can re-register a remote by name with `macus client setup`.
- **The appliance.** An appliance that does not serve vsock 8446 needs `macus runtime upgrade`. Incus data is preserved throughout. A failed stage leaves the old path in place.

## Open questions

- **Approvals.** Answered on 30 December 2026: with the CLI and in the app, which uses the CLI ([`allow-app-agent-requests`](../allow-app-agent-requests/design.md)). Stage 1 needs only the CLI. While the app is closed, nothing tells the owner that a request waits, and it ends after at most five minutes (decision 12).
- **Leaf certificate type.** Should control-name leaves be ECDSA P-256, for TEALS compatibility with Docker clients, or match the gateway's P-384?
- **Root CA storage.** Is the root CA key in the login Keychain reachable from the headless server job on every supported macOS version, or does the owner-only file become the default?
