# Design

## Context

See [proposal.md](proposal.md). Today's client is the `macus` CLI. It reads `STATE/server/endpoint.json` and `local-cli.token` (`GatewayEndpoint.discover`), pins the server's leaf certificate over TLS 1.3 (`HTTPSGatewayClient`) and calls `/runtime` with a bearer credential. Native Incus `/1.0` is a different door: `Macus.Proxy.Host` admits a caller only by a client certificate that gateway trust grants the `incus` scope (`Trust.lookup(store, der, now, "incus")`). `macus client setup` enrolls the `incus` CLI's certificate with a single-use token bound to that certificate's fingerprint (`TrustTokenStore.issueBound`).

Gateway trust is scoped (`add-docker-engine`, its task 3.2). Each enrolled certificate holds exactly one scope, and the scope is the file it is stored in: `server/trusted-certificates.json` for `incus`, `server/trusted-docker-certificates.json` for `docker`. A `docker` certificate is admitted only to the Docker Engine API paths; native routes refuse it. Both are listed and removed through `/1.0/certificates`, so `incus config trust remove` revokes either. Native exchanges recheck their grant within the 5 s gateway bound themselves (`Macus.Proxy.Host.valid?/3`); Docker relays do not, so `Macus.Docker.Revocation` sweeps them, reading trust once per sweep (`Macus.Proxy.Trust.snapshot/1`).

The server is Phoenix 1.8 on Cowboy. `Macus.Application` already supervises `{Phoenix.PubSub, name: Macus.PubSub}` and the endpoint is configured with it, but nothing publishes or subscribes and no socket is mounted. Every public request enters one Cowboy TLS listener, on `teals` (the default since 2026-12-05) or, with `"transport": "ssl"`, on OTP `:ssl`. `Opsmaru.Incus.Gateway.CowboyHandler` serves native raw upgrades. On `ssl` it hands everything else to `MacusWeb.Endpoint`; on `teals`, `Macus.Gateway.DockerHandler` sits between them, takes the Docker paths (`Macus.Docker.docker_path?/1`: `/_ping`, `/grpc`, `/session` and versioned `/vN.NN/…`) and hands the rest to the endpoint. `Macus.Auth.Streams` closes streams of a revoked bearer credential within 5 seconds. `Macus.Runtime.Client` makes passive requests to Swift's `runtime.sock`, whose routes are request/response only.

`add-gateway-access-log` adds `STATE/logs/gateway-access.log`, one JSON line per finished exchange with schema version `v` and an `id` (`BOOT-SEQ`), rotated by size, and a Swift reader for `macus server logs`. Docker exchanges are recorded there too, with `"protocol": "docker"`, the library's route template as `operation` and `"admitted_as": "docker"`.

The runtime status (`RuntimeProgress`) carries a `state` (`absent`, `stopped`, `starting`, `ready`, `stopping`, `failed`) and, while a lifecycle operation runs, an `operation` (`start`, `upgrade`, `rollback`), an allowlisted `phase` and `last_error`. `state` and `ready` do not say whether Incus is open to clients. `RuntimeService.upgrade()` keeps `state == .ready` (and `ready` can stay true) through its staging checks and through `reading_inventory`, but it calls `closeClientAccess()` before that read. From then until the upgrade commits or fails, the daemon refuses client streams with `closedToClients` and has ended the open ones. That condition is the actor's private `clientsClosed` flag, which no status field shows today. Rollback needs a stopped runtime and does not close access this way.

## Goals / Non-Goals

**Goals:** one window that shows runtime state, instances, the processes and agents inside an instance, a terminal into an instance and the gateway access log; updates pushed by the server, never polled by the client; built with the project's toolchains; no effect on a headless install.

**Non-Goals:**

- Managing workloads (create, start, stop, delete, configure, snapshot, file transfer). These stay with standard Incus clients.
- Runtime lifecycle from the app (`start`, stop, restart, reset, upgrade, gateway configuration, token administration).
- Client-to-server commands on the live channel. It is a feed.
- Remote Macus hosts for the app. The channel is reachable wherever the gateway is; the app serves the state directories of the logged-in user on this Mac.
- A menu bar item, notifications, launch at login.
- App Store distribution, sandboxing, Developer ID signing, notarization, a Homebrew cask.
- iOS, iPadOS or any other platform.

## Decisions

### 1. SwiftUI, in its own SwiftPM package in this repository

| Option | Verdict |
| --- | --- |
| **SwiftUI app as a second SwiftPM package, `App/`, depending on this one by path** | Chosen. Reuses `GatewayEndpoint`, the pinning code, trust stores and the log reader through `Macus`'s public API; one toolchain, one `check.sh`, strict Swift 6 concurrency throughout. |
| SwiftUI app as targets in the root package | Rejected at implementation (task 1.2). The Homebrew formula and `install-local.sh` run `swift build -c release` for every product, so they would compile the app; and SwiftPM resolves every dependency of a package whatever product is built, so even `--product macus` would fetch the app's dependencies for a headless install. |
| Xcode project in or beside the repository | Rejected. Adds a second build system the canonical checks do not cover. SwiftPM cannot produce a bundle, but a short script can (decision 10). |
| Web UI served by Phoenix (LiveView) | Rejected. Adds HTML, session auth and assets to the gateway; cannot read the log when the server is stopped; is not what was asked for. The live channel in decision 3 would serve one later. |
| Tauri/Electron | Rejected. A second runtime and none of the Swift reuse. |
| Terminal UI in `macus` | Rejected. Grows the executable that is meant to stay small. |

**macOS 26 and Liquid Glass.** The app's package targets macOS 26 (owner decision, 2026-12-10). The root package keeps macOS 15, so the runtime, the services and `macus` are unaffected; a package may depend on one with a lower minimum. The interface follows Apple's SwiftUI conventions and gets Liquid Glass from system containers rather than custom drawing:

- `NavigationSplitView` for the sidebar, `.toolbar` for actions, `.inspector` for side panels, `.sheet` for confirmations, `Picker` with the segmented style for view switches, `Table` for records and `ContentUnavailableView` for empty and unavailable states.
- `.glassEffect` in a `GlassEffectContainer`, `.buttonStyle(.glass)` and `.buttonStyle(.glassProminent)` only for custom controls that float above content.
- Content such as tables, details and figures is not drawn on glass, and views add no hand-made backgrounds or materials behind the system's chrome.

Keeping macOS 15 with `#available` fallbacks was rejected: the app is optional and built locally, and a second appearance would double what has to be checked.

Targets of `App/Package.swift` (package `macus-app`, depending on `.package(name: "macus", path: "..")`):

- `MacusAppCore` (library): discovery, channel client, native transport, exec, log tailing, and `@Observable` view models. Depends on `Macus`. No SwiftUI or AppKit, so it is unit-testable.
- `MacusApp` (executable): SwiftUI scenes and views, plus the SwiftTerm view. Depends on `MacusAppCore`.
- `MacusAppCoreTests`: imports `Macus` without `@testable`, so the app's tests prove that what it uses is public.

The root package gains no target or dependency, and `Integration/scripts/check-app-boundary.sh` checks that it names no app target or UI dependency, that its `Package.resolved` pins no app dependency and that `macus` links no UI framework or SwiftTerm symbol. VZ code stays in `Sources/Macus/Virtualization` and the app never calls it. `MacusAppCore` depends on the whole `Macus` target, so the app binary does link Virtualization.framework; the promise is that it never uses it (no VM is created, started or configured from the app), checked by a test that the app targets reference no `VZ` symbol. Splitting a client-only library out of `Macus` so the app does not link the framework at all is left for later.

### 2. Client of the public gateway only

The app uses what the CLI uses: `endpoint.json`, the pinned certificate, TLS 1.3, no system trust, proxies, cookies or redirects. It does not open `runtime.sock` or `incus.sock`, and does not run `macus` or `incus` as a subprocess. A missing endpoint is shown as "Macus is not set up here; run `macus start`", not repaired.

### 3. Server push over Phoenix Channels, not client polling

The first draft of this design had the app poll `/runtime/status` every 5 s, refresh resource figures every 10 s and run a process-listing exec every 5 s per open view. That makes every client pay for every refresh, multiplies with clients, and shows changes late. It is replaced.

| Option | Verdict |
| --- | --- |
| **Phoenix Channels on a `/live` socket, fed by `Macus.PubSub`** | Chosen. Both ship with Phoenix and PubSub is already supervised. One socket multiplexes topics, with join authorization, heartbeat and presence of subscribers built in. Each source is observed once and fanned out. |
| Server-Sent Events under `/runtime/events` | Rejected. One connection per topic, no join-time authorization per topic, and Incus data would sit under a runtime path. |
| The app holding its own native `/1.0/events` WebSocket | Rejected as the main path. It covers instance lifecycle only; runtime state and processes would still be polled, and every client repeats the subscription. |
| Client polling | Rejected, above. |

**Socket.** `socket "/live", MacusWeb.LiveSocket, auth_token: true, websocket: [connect_info: [:peer_data], …], longpoll: false` in `MacusWeb.Endpoint`, before the router. `auth_token` is a socket option: Phoenix overrides the transport's own with it. The WebSocket path is `/live/websocket`. Long polling is disabled: it would be polling by another name. Frame size, idle timeout and the number of sockets are bounded (64 KiB client frames, 60 s without heartbeat, 32 sockets). The socket bound is a set of numbered slots in a unique-key registry (`Macus.Live.Sockets`) that each socket process claims when it starts, so it holds however many connections arrive at once. Credentials are checked first and refused with 403. An admitted client that finds every slot taken gets 503 from the transport's `error_handler` instead, so the app's client retries a temporary limit and stops only on refused credentials. A request with an `Origin` header is refused: the clients are native and send none, and a browser page must not open a socket with a client certificate the browser presents.

**Both transports.** The socket must work on `teals`, the default, and on `ssl`. On `teals` an upgrade to `/live/websocket` passes `Opsmaru.Incus.Gateway.CowboyHandler` and `Macus.Gateway.DockerHandler` before it reaches the endpoint through `Plug.Cowboy.Handler`. `/live` is not a Docker path, so the Docker handler hands it on, but a Phoenix upgrade has not yet been carried through that chain, and on `teals` the TLS peer certificate comes from the `teals` listener rather than OTP `:ssl`. Task 2.1 proves both before anything is built on them. `/live` stays outside `Macus.Docker.docker_path?/1`; a later change that widens the Docker paths must keep it so.

**Topics.**

| Topic | Join reply | Pushes | Source |
| --- | --- | --- | --- |
| `runtime` | current status | `status` on every change of state, operation, phase, last error or Incus access | Swift runtime state stream (decision 5) |
| `instances` | all instances, all projects | `upsert`, `remove` | one Incus events subscription held by the server |
| `instance:PROJECT:NAME` | latest process and resource snapshot, or why none | `snapshot`, `unavailable` | one streaming exec per watched instance (decision 7) |
| `access` | the most recent 200 records | `records` (a batch) | the access log's telemetry handler (decision 9) |

Payloads are versioned with `v`, like the access log. Uptime is not pushed: the status carries the start time and the client counts.

**The `instances` topic's payload.** An instance is `{"project", "name", "type", "status", "image"}`, `type` being `container` or `virtual-machine` and `image` the image description or null; lists are ordered by project and name. The join reply is `{"instances": [...]}`, `{"pending": true}` or `{"unavailable": reason}`. `upsert` carries the instances that are new or changed, `remove` the `{"project", "name"}` of those that are gone, and `unavailable` a reason. The first list after `unavailable` or `pending` is an `upsert` of every instance with `"complete": true`, which replaces the client's list, so an instance removed while the topic was unavailable does not linger. The observer (`Macus.Live.Instances`) subscribes to lifecycle events across projects first and then lists every project, so no change between the two is missed; each event about an instance refetches that instance alone in its project (a rename also refetches the old name, and a 404 removes it), at most 32 at once, beyond which it lists everything again. It renews the subscription before the stream's one-hour lifetime and after an event-queue overflow, listing again without becoming unavailable. It follows `incus_access` by subscribing to the runtime observer, which also keeps that observer running for a client that holds only a certificate.

**The `instance:PROJECT:NAME` topic's payload.** A snapshot is `{"processes", "process_count", "addresses", "resources", "booted_at"}`. A process is `{"pid", "ppid", "name", "state", "args", "cwd", "started_at", "cpu_s", "rss"}`: `started_at` in Unix seconds from the instance's boot time, so it does not change between snapshots, `cpu_s` the CPU seconds used and `rss` bytes. At most 4,096 processes are listed by pid, `process_count` counting all; the script's own processes and kernel threads (marked `PF_KTHREAD` in their `stat` flags, never by pid, since pid 2 is an ordinary process in a container) are left out. Text that is not valid UTF-8, including a command line cut inside a character, has the invalid bytes replaced with U+FFFD. Addresses are the instance's global addresses, `{"family": "inet", "address"}` from `/proc/net/fib_trie` and `{"family": "inet6", "address", "prefix", "interface"}` from `/proc/net/if_inet6`, read by the same script. `resources` is `{"cpus", "cpu_percent", "memory_total", "memory_available"}`, `cpu_percent` the use since the previous snapshot. The join reply is `{"snapshot": ...}`, `{"pending": true}` or `{"unavailable": reason}`; pushes are `snapshot` (the whole snapshot each time it changes) and `unavailable`. The exec's streams last an hour and are renewed before then without the topic becoming unavailable. The observer (`Macus.Live.Instance`) follows the instances observer, which validates the names against the instance list and carries `incus_access`. A topic with invalid names is refused with `invalid_topic`, and one that would make a ninth instance watched with `watch_limit`.

**Observers.** `Macus.Live` holds one observer process per source under a `DynamicSupervisor`. An observer starts when its topic gets its first subscriber and stops a short grace period (5 s) after its last, so nothing is watched when nobody is looking and a quick rejoin does not restart the source. Observers broadcast on `Macus.PubSub`; channels only forward. An observer that crashes is restarted with backoff and its topic receives `unavailable` with a reason, never silence presented as current. A source that fails (an error result, a raise or an exit) is ended and restarted by its observer with a backoff doubling from 1 s to 30 s, reset by its first value, and `unavailable` is pushed at once. A source may also report `unavailable` itself and keep running, as the Incus topics do while Incus is closed, without backing off. Every broadcast carries the observer's pid and a sequence number, and a subscriber takes only its own observer's entries above the one it was given. An observer process that exits takes nothing with it: its subscribers see it go, show the topic as unavailable and subscribe again, starting a new observer from `pending`. A process holds one subscription per topic, which a channel process does.

**Read-only.** Channels implement `join` and reject every other client event, text or binary, with `not_allowed`. Phoenix itself answers only the heartbeat on `phoenix`, `phx_join` and `phx_leave`, and refuses an event for a topic that is not joined (`unmatched topic`), so nothing on the socket can reach a mutation. A test enumerates the application's channel modules, so a new topic cannot be added without its refusal being checked.

**Slow subscribers.** A push is a message from the channel process to its socket process, and observers broadcast on `Macus.PubSub` without waiting for anyone, so a client that reads slowly or not at all holds up only its own socket process. On both transports every connection writes on its own (`ranch_ssl`'s sender, or `teals`' per-connection writer behind its queued-bytes bound), and the TCP socket's 30 s `send_timeout` with `send_timeout_close` (Ranch's default on both) closes a connection whose peer has read nothing for that long, which bounds what a stalled socket holds. Observers log their start with the subscriber that caused it, each other subscriber joining and leaving, and their stop with the last one; a channel names its socket's certificate (or, without one, its bearer credential's principal) and an observer the topic it follows, so the sampling exec, which is not in the gateway access log, can be traced to the certificate that caused it.

**Not in the access log.** `/live` is not a native Incus exchange and is not recorded there, like `/runtime` and `/mcp`.

**Client.** `MacusAppCore` implements the Phoenix Channels V2 JSON protocol on `URLSessionWebSocketTask` with the pinning delegate: join, reply matching, the protocol heartbeat (30 s; one unanswered when the next is due ends the connection), and reconnecting and rejoining with backoff doubling from 1 s to 30 s, reset once the server has answered. A certificate mismatch or refused credentials stop it rather than retry: the first needs the endpoint discovered again, the second new credentials. Its tests replay frames that the server's own test records from the real socket and checks on every run. It is about one file; a third-party client library is not justified and would have to meet strict Swift 6 concurrency.

**Reconnecting without a timer.** When the socket cannot connect because the server is down, the app watches `STATE/server/endpoint.json` with a file-system event source and connects when the server publishes it. Backoff applies only to a server that is published but refusing.

### 4. Channel authorization reuses the gateway's two rules

The gateway already has two rules: runtime requests need a scoped bearer credential; native Incus needs a client certificate that gateway trust grants the `incus` scope. The socket applies both, per topic, and adds nothing.

- **Connect** accepts a bearer credential, a client certificate with the `incus` scope, or both. The bearer token travels in the WebSocket subprotocol header through Phoenix's `auth_token` option, never in the URL: `Sec-WebSocket-Protocol: phoenix, base64url.bearer.phx.<token>`, the token in standard base64 without padding (as Phoenix decodes it, despite the prefix), and the server answers with the `phoenix` subprotocol. A query carrying anything but `vsn` is refused, and a token that does not verify refuses the connection even with a trusted certificate. The certificate is the TLS peer certificate from `peer_data`, resolved with `Trust.lookup(store, der, now, "incus")`, the same check `Macus.Proxy.Host` makes. A certificate with only the `docker` scope counts as no certificate: with no valid bearer credential the connection is refused before any topic exists.
- **`runtime`** requires a bearer credential with `runtime.read`.
- **`instances`** and **`instance:*`** require a certificate with the `incus` scope. Neither a bearer credential alone nor a `docker` certificate opens them, exactly as neither opens `/1.0`. This matters more here than on `/1.0`: joining `instance:*` makes the server exec inside an instance, which a Docker credential must never cause.
- **`access`** requires the owner-local credential: the bearer credential whose principal is `macus-local-cli`, which `macus start` writes to the 0600 `STATE/server/local-cli.token`. Access records name every caller and every path, and today only the owner of the state directory can read them. Whoever can read that token can read the log file, so this rule opens the records to nobody new. A trusted certificate of either scope or any other bearer credential, including one with `runtime.read`, is refused: a remote client must not learn what other callers do.
- **Revocation.** The socket registers its bearer credential with `Macus.Auth.Streams`, which already closes streams of a revoked bearer credential. A Phoenix socket is neither a native exchange, which rechecks its own grant, nor a Docker relay, which `Macus.Docker.Revocation` sweeps, so nothing existing rechecks its certificate. Sockets admitted with a certificate register it, by fingerprint and DER, in a live socket registry, and `Macus.Live.Revocation` sweeps that registry every second the way `Macus.Docker.Revocation` sweeps Docker relays: it reads trust once per sweep (`Trust.snapshot/1`) and closes every socket whose certificate no longer has the `incus` scope (removed, expired, or unreadable from a safe store). A socket whose bearer credential is still valid is closed too, not downgraded: the client reconnects and joins only what its remaining credential allows. Both paths close a socket the way Phoenix documents: every socket has its own id (`id/1`), one per socket because a socket may hold both credentials and Phoenix allows one id, recorded with its slot and its stream registration, and revocation broadcasts `"disconnect"` to that id. The close is a normal one, so the client learns of the revocation from the 403 its reconnect receives, not from the close code. Removing either credential therefore closes the socket within the gateway's 5 s bound.

Observers read Incus through the server's own client on `incus.sock`, as `/mcp` execution does. That is why authorization is checked at join, before a subscriber can cause any backend access.

### 5. Runtime state stream from Swift

The server needs to be told about state changes, or it would poll `runtime.sock` on the app's behalf. The daemon gains `GET /v1/runtime/events`: a chunked response of newline-delimited JSON on the private socket, one object with the full status on connect and one whenever the status's `state`, `operation`, `phase`, `last_error` or `incus_access` changes. A `RuntimeState` transition alone is not enough: a start spends most of its time in `starting` while `phase` moves through provisioning, an upgrade's commit or rollback changes `operation`, and an upgrade closes Incus to clients while `state` stays `ready`.

**Incus access is reported, not inferred.** Each stream line is the `RuntimeProgress` object plus `incus_access`: `"open"` when `state == .ready`, guest health is known and `clientsClosed` is false, otherwise `"closed"`. `closeClientAccess()` and the reset of `clientsClosed` at the end of an upgrade are assignments the actor makes, so they emit like the others. Consumers decide whether Incus data can be current from `incus_access` alone, never from `state`, `ready` or `operation`. `operation == "upgrade"` is not enough either: Incus is still open during the staging checks. The field is added only to the private stream; the public `/runtime` status is unchanged in this change. `elapsed_seconds` changes every second and alone does not emit; the client counts it from the last status. The `RuntimeService` actor already owns every one of those assignments, so it yields to registered continuations where it makes them, and emits only when the published fields differ from the last line. Each assignment queues one publish job on the actor, which runs when the actor next suspends, so the assignments one step makes together (a failure's state and error, or the resets that end an upgrade) are one line, and a value no other caller could observe, such as a phase set and replaced without suspending, is not sent. The stream is bounded to 8 concurrent readers; a ninth is refused with 503 `unavailable`. It sends an empty line every 30 s, and a reader that has gone is released when that write fails. A reader that stays connected but stops reading is released when a write exceeds the control socket's 15 s send timeout. A reader that falls behind keeps only the latest 16 statuses, since each is whole. A reader that joins while a publish is queued gets the current status once: the queued change goes to the readers already connected first.

Not every transition starts in the actor. An unexpected guest exit and lost guest health are discovered today by `refresh()`, which runs only when something reads status; with client polling gone, nothing would read, and the Overview could show `ready` indefinitely. Two additions close that:

- **Driver stop.** The VM driver's stop callbacks (the `VZVirtualMachineDelegate` stop and error callbacks, and the guest's power-off) call into `RuntimeService`, which runs the same transition `refresh()` would and so yields it to the stream.
- **Guest health.** While at least one events reader is connected, `RuntimeService` runs `refresh()` itself every 5 s, so lost bridge health becomes a transition without a client read. With no reader it does nothing, as today. A check cancelled because the last reader left changes nothing, so it never fails a healthy runtime. This is one check inside the daemon, not one per client.

`Macus.Runtime.Client` gains a streaming read used only by the `runtime` observer. The route is private: it is not added to the public `/runtime` API.

**The `runtime` topic's payload.** The runtime observer (`Macus.Live.Runtime`) holds `{"status", "incus"}`.
- `status` is the stream's latest line, restricted to the documented keys.
- `incus` is one of:
  - `{"state": "closed"}` while access is closed: no figure is current and none is read;
  - `{"state": "reading"}` while the two reads run;
  - `{"state": "open", "version", "resources"}`. Each figure is `{"value": ...}` or `{"unavailable": reason}`, and `resources` is `{"cpus", "memory": {"total", "used"}, "disk": {"total"}}`.

The reads run once each time `incus_access` becomes `"open"`, as the server's own principal through `Macus.MCP.IncusHost`. A read still running when access closes, or when the stream ends, is cancelled. Status lines that arrive together are pushed one at a time, in order.

The join reply is the value, `{"pending": true}` before the first line, or `{"unavailable": reason}`. Pushes are `status` with the value and `unavailable` with a `reason`. Every payload carries `"v": 1`.

The observer treats each of these as a source failure and reconnects with backoff:
- `runtime.sock` absent, unsafe or refusing;
- a malformed line;
- the end of the stream;
- no line or keep-alive for 75 s.

When a stream ends, `incus_access` is no longer known, and `"closed"` is broadcast to the Incus observers on `runtime:incus_access`.

### 6. The app's own identity, enrolled once with consent

The app needs a certificate with the `incus` scope for the Incus topics and the terminal.

- **Rejected: reuse the `incus` CLI's key** from `INCUS_CONF`. Revoking one would revoke both, and the app would read another program's private key.
- **Rejected: a bearer scope that admits Incus observation.** It changes the gateway's authentication model for one client.
- **Chosen: a dedicated identity.** On first use the app generates a P-256 key and a self-signed certificate named `Macus.app`. When the owner clicks *Connect to workloads*, it issues a bound enrollment token through `TrustTokenStore.issueBound` (owner-local file administration, as `macus client setup` does) and redeems it with the native enrollment request. The token carries the `incus` scope (the default, as `macus client setup` issues it); the app never issues a `docker` token, and a certificate that trust already holds with the `docker` scope cannot be re-enrolled as `incus` (the server answers 409), which the app reports instead of retrying. An unredeemed token is revoked. Nothing is enrolled before the click; until then the app joins `runtime` with the local CLI credential and shows the access log.

The key and certificate are stored as 0600 files in a 0700 directory, `~/Library/Application Support/Macus/app-identity/`, one identity for all state directories. The Keychain was considered and deferred: with ad-hoc signing each rebuild is a different code identity and would prompt or lose access.

If the certificate is later removed from trust, the socket closes. The app returns to the *Connect* state and does not re-enroll itself.

### 7. Looking inside an instance

**Processes without repeated exec.** Neither Incus nor Linux offers a subscription to a process table, so something must sample it. The sampling happens once, inside the instance, not per client and not per request: the `instance:*` observer starts **one** non-interactive exec of a fixed POSIX `sh` script that loops, every 2 s reading `/proc/[0-9]*/{stat,status,cmdline}`, `readlink`ing `cwd`, reading the instance's CPU and memory counters, and writing one length-prefixed snapshot to stdout. The observer parses each snapshot and broadcasts it only when it differs from the last. When the last subscriber leaves, the observer closes the exec and the loop ends with it.

- Reading `/proc` directly avoids depending on `ps`, whose flags differ between procps and BusyBox.
- The script is a constant. Nothing a client sends is interpolated into it; the project and instance names from the topic are validated against the instance list and passed as API path segments only.
- Bounds: 1 MiB per snapshot, 8 watched instances at once, 4,096 processes per snapshot (further ones counted, not listed).
- Unavailable cases are pushed as `unavailable` with a reason: Incus closed to clients (the runtime is not ready, or an upgrade has closed access while it is still `ready`), instance not running, no `sh` in the image, a VM without the Incus agent, exec ended. The `instances` topic is likewise `unavailable` while Incus is closed. Both observers follow `incus_access` from the runtime observer over `Macus.PubSub`. When it becomes `"closed"` they push `unavailable` at once, end their Incus subscription or exec, and do not retry. When it becomes `"open"` again they resubscribe and push fresh data. The daemon ends open client streams as it closes access, so a stream can break, or a request be refused with `closedToClients`, just before the status line arrives. Either is treated the same way: as Incus closed, not as a failure to back off from, and never by presenting the last data as current. If access is still `"open"` after a short settle delay (1 s), the observer tries again; a second failure while access stays open is a source failure, backed off from like any other.

**Agents.** "Agent" here means (confirmed by the owner, 2026-11-23) a process whose executable or first argument matches a list of known agent programs. The default list is `claude`, `codex`, `gemini`, `opencode`, `aider`, `amp`, `goose`, and is editable in the app's Settings. Matching is done in the app, so the server stays a neutral feed. Matching processes are grouped at the top with PID, command, working directory, age, CPU time and resident memory; their child processes are nested under them. This is observation only: nothing can signal a process.

**Terminal.** An interactive exec over the native `/1.0` WebSockets with a PTY, opened by the app with its own certificate and rendered by SwiftTerm, with window-resize control messages. This is not on the live channel: it is an Incus stream and stays native. The command is the instance's login shell (`su -l` for the selected user, default root, falling back to `sh`). It opens only when the owner clicks *Open shell*, closes with its view, and is limited to four concurrent sessions. It is recorded in the access log under the app's certificate.

### 8. Views

A `NavigationSplitView` with three sidebar entries.

- **Overview.** The `runtime` topic. Three distinct conditions: server not reachable; server up with the runtime not ready, showing which of `absent`, `stopped`, `starting`, `stopping` or `failed` it is, the running `operation` (`start`, `upgrade`, `rollback`) and its `phase` while one runs, and `last_error` (the failure reason, or the operation a daemon restart undid); runtime ready (state, uptime and endpoint URL from the runtime status; Incus version from `GET /1.0` and CPUs, memory and disk from `GET /1.0/resources`). An upgrade that has closed Incus while `state` is still `ready` is shown as the upgrade with its phase, and the Incus figures are marked as not current; the Overview presents the runtime as ready only while `incus_access` is `"open"`. The runtime status carries no Incus or resource figures, so the `runtime` observer reads those two Incus routes once each time `incus_access` becomes `"open"` and adds them to the status it pushes; a figure whose read failed is pushed as `unavailable` with the reason and shown that way, never left blank or stale. No controls.
- **Instances.** The `instances` topic. Columns: name, project, type (container/VM), status, image. Addresses and resource use change without a lifecycle event, so they are shown in the instance detail, from its live snapshot, not in the list. The list includes every project, so it shows the Docker engine instance in `macus-containers` once `macus docker setup` has created it; it is listed like any other instance and is not hidden or given controls.
- **Instance detail.** *Summary*, *Processes* (joins `instance:PROJECT:NAME` while visible, leaves when hidden), *Terminal*.
- **Access log.** Decision 9.

One state directory per window: `--state-dir DIR` at launch, else the one picked in Settings, else the CLI's default (`MACUS_STATE_DIR`, `TIM_STATE_DIR`, `~/.tama/incus-mac`). A launch with `--state-dir` keeps its directory while Settings change; the Settings choice is the app's own preference and applies to later launches. An unusable selection is shown, never replaced by another directory. The CLI's path and ownership checks apply unchanged because the same functions are called, and discovery reports which condition stopped it (state missing, not set up, credential missing, unsafe ownership, malformed endpoint) without creating or repairing anything.

### 9. Access log: a topic for live records, the files for history

**Record identity.** To merge a pushed record with the same record read from a file, each record needs an identity. Every record carries `"id": "BOOT-SEQ"`, directly after `v`: `BOOT` is 64 random bits chosen when `Macus.Proxy.AccessLog` starts, as 16 lowercase hex digits, and `SEQ` is a decimal counter from 1. The key is added by `add-gateway-access-log` itself (its task 2.7), at this change's request, and keeps that log's schema version at 1. `SEQ` is taken when the exchange's stop event is handled, before the decision to drop, so within one boot a gap marks a record that was not written, whether dropped under overload or lost to a formatting error. Concurrent exchanges can reach the file slightly out of `SEQ` order, so a reader orders by `id` within a boot and does not rely on file order.

**Publishing.** Where the telemetry handler formats a line (`AccessLog.line/5`), it also hands that line, after logging it, to a small server process (`Macus.Live.Access`): the same JSON object, with exactly the documented keys and nothing else. The hand-off is a message send: it does not wait for a subscriber or for the disk, so the access log's rule that recording never holds up an exchange is kept. The channel pushes each line as written (a JSON fragment), so a pushed record is its line byte for byte. The process keeps the last 200 records in memory for the join reply and coalesces pushes into batches of at most 200 records or 100 ms, so a burst of requests is one frame, not hundreds. A subscriber that joins while a batch is pending gets those records in its reply, after the batch has gone to the earlier subscribers, so none is missed or repeated. A subscriber whose channel and socket processes together hold 16 or more messages when a batch is due has its channel closed (`phx_error`) and can rejoin; it never slows the handler.

The topic carries exactly the records the handler formats. A record the handler drops is neither written nor pushed; subscribers see it as a `SEQ` gap and as `dropped_before` on the next record, the same as a reader of the file. The handler's drop branch returns before formatting, and building a record there only to push it would add work at the moment the server is overloaded.

**The app.** The files remain necessary: they hold history and they work when the server is stopped, which a channel cannot. So the view has two inputs and one table keyed by `id`:

- On open it loads history from the files.
- While joined to `access`, new rows come from the topic. Duplicates are dropped by `id`, and rows of one boot are ordered by `SEQ`.
- **Switching from files to the topic.** The file reader keeps its position and keeps following until the topic is proven to cover everything after it: that is, until the join reply (or a later push) holds a record of the same boot whose `SEQ` is at or below the next `SEQ` the reader expects. The 200-record join reply usually overlaps at once. If more than 200 exchanges finished in between, the reader carries on through the files until it reaches the reply's oldest record, and only then stops. Records the handler dropped are gaps in both and are not waited for. A new boot in the reply ends the old boot's records in the files, so the reader finishes them first.
- While not joined (server stopped, or the socket is down), it follows the files with a file-system event source. Neither path is polling.
- A record with no `id` (written before this change) can only come from a file and is keyed by its position.

For the files it uses the reader `add-gateway-access-log` adds for `macus server logs` (ownership validation, archives oldest first, follow across rotation). That reader, `GatewayAccessLog` in `Sources/Macus/Client`, is internal to the `Macus` module; this change makes the part the app needs public (task 1.3).

- Loads the most recent 5,000 records and follows new ones. The oldest rows are discarded past 50,000.
- Columns: time, caller, method, path, status, outcome, duration, bytes in/out. Caller is a short fingerprint, replaced by a name when it is the app's own or matches a gateway trust entry of either scope; a `docker` caller is labelled as such. Trust is read through the `Macus` library's lookup, which covers both trust files, never by parsing `trusted-certificates.json` alone.
- Docker exchanges (`"protocol": "docker"`) are rows like any other. Their path column shows the recorded route template (`operation`), and the protocol filter offers `docker` alongside the native protocols. A record whose `protocol` or `admitted_as` value the app does not know is still shown, with the raw value.
- Filters: text over path, caller, outcome, protocol. A `dropped_before` marker is its own row.
- A record with a higher `v` than the app knows is shown from the keys it understands; a malformed line is skipped and counted.
- A missing file is an explained empty table. An unsafe directory is an error and nothing is read.

### 10. Building and delivering

`swift build -c release --product MacusApp` in `App/` produces a plain executable. `Packaging/app/build-app.sh` assembles `Macus.app` (executable, `Info.plist` with bundle identifier `com.upmaru.macus.app` and `LSMinimumSystemVersion` 26.0, icon), then ad-hoc signs it. No entitlements are needed: the app is not sandboxed (it must read the state directory) and uses no VZ.

The Homebrew formula keeps installing only `macus` and the server release. Installing or removing the app never touches state, launchd jobs or gateway trust; removing its trust entry is done by the owner with a standard Incus client (`incus config trust remove`), which the gateway serves from its own trust store.

The live channel ships with the server release whether or not anyone builds the app.

### 11. Concurrency and testing

- **Server:** `Phoenix.ChannelTest` for connect and join authorization (each credential combination against each topic, including `access` refused to every credential but the owner-local one), rejection of client events, payload shapes, revocation closing the socket, observers starting on first join and stopping after the last, the snapshot parser, and every bound. Observers take their source as a behaviour so tests feed them fixtures.
- **Swift daemon:** the events route emits on each transition, enforces its reader bound and releases a reader that disconnects.
- **App:** view models are `@MainActor @Observable`; clients are actors or `Sendable` structs behind protocols. `MacusAppCore` tests cover discovery failures, enrollment, the channel protocol (join, reply, heartbeat, rejoin), reduction of `upsert`/`remove`/`snapshot` pushes, agent matching, exec framing and log tailing across rotation. A test asserts the app schedules no repeating timer for data.

`Integration/scripts/check.sh` and `check-server.sh` cover the new code. There are no UI snapshot tests in this change.

## Risks / Trade-offs

- **A new public route.** `/live` is new surface on the security boundary. Mitigation: no new credential type or scope; authorization per topic by the two existing rules; read-only channels; bounded sockets and frames; the same revocation bound.
- **The Phoenix socket behind the shared Cowboy handler is unproven here.** Non-native requests reach `MacusWeb.Endpoint` as a plug, and Phoenix upgrades through the plug adapter, but this path has only carried HTTP so far. Mitigation: task 2.1 proves the upgrade through the real listener before anything is built on it.
- **Server-side observation acts with the server's Incus access.** A subscriber causes an exec in an instance. Mitigation: only a trusted certificate can join those topics, which already permits exec; the script is fixed; watched instances are bounded.
- **Process observation is still sampling.** It is one loop per watched instance instead of one request per client per interval, and it stops with the last subscriber, but a 2 s loop runs in the instance while someone is watching.
- **The sampling exec is not in the gateway access log**, because it does not pass through the gateway. Mitigation: the server logs when an instance observer starts and stops, and for which certificate.
- **Two inputs to one table.** The access view merges a topic and files. Mitigation: one key (`id`), one rule (first seen wins), and tests for join during a burst, rejoin after a gap and rotation.
- **Trust scopes.** A Docker credential exists on every Macus where `macus docker setup` has run. If the live channel checked "in gateway trust" instead of the `incus` scope, that credential could make the server exec inside instances. Mitigation: every certificate check on the socket names the `incus` scope, and the channel tests include a `docker` certificate against every topic.
- **Revocation needs its own sweep.** A Phoenix socket is not covered by native grant rechecks or by `Macus.Docker.Revocation`. Mitigation: `Macus.Live.Revocation`, modelled on the Docker sweeper and tested the same way (removed, expired, rescoped and unreadable store).
- **Concurrent work in the server.** `add-docker-engine` is still open. Its gateway work (dispatch, transports, scopes) is done, and its remaining server tasks (the engine catalog loader, the engine project and the init shim) do not touch the handler chain, but both changes edit `server/` at the same time. Mitigation: the server phase of this change starts from the current `develop`, and task 2.1 is rerun if the gateway handler chain changes before this change merges.
- **Coupling to an unarchived change.** The `id` key and the Swift reader belong to `add-gateway-access-log`. Mitigation: the key is implemented there; task 2.9 confirms it is merged before the topic is built.
- **SwiftTerm is a new dependency.** Pinned exactly, linked only into `MacusApp`, and only in the `App/` package. SwiftTerm 1.21 compiles a Metal shader, which on Xcode 26 and later needs the separately installed Metal Toolchain component (`xcodebuild -downloadComponent MetalToolchain`). It is therefore added with the terminal (task 6.4), not with the targets, and from then on development machines and CI need that component to run `check.sh`.
- **Ad-hoc signing.** Gatekeeper will not open a copied build without the owner's override. Documented; the supported path in this change is building locally.
- **Rule reversal invites scope growth.** The `native-app` spec states the read-only boundary as a requirement, so a workload or lifecycle control needs its own change.

## Open Questions

- **Remote readers of `access`.** The topic is owner-local. Letting a remote operator follow access records would need a new bearer scope and its own review.
- **Runtime start/stop in the app.** Left out. `start` activates launchd jobs and may bootstrap; it deserves its own change with its own confirmation rules.
- **Menu bar status item.** Cheap once the `runtime` topic exists; left out to keep the first version to one window.
- **Other subscribers.** `macus runtime status --watch` and a central connector could use the same topics. Not in this change.
