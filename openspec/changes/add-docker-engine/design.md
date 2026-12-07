# Design

## Context

**The library.** `opsmaru_containers` 0.1.0 is a pure OTP library (`Opsmaru.Containers.*`, no application callback). The host supplies:

- `Opsmaru.Containers.Host` callbacks: `context/1` (verified identity and target), `authorize/2` (classified request) and `map_bind_source/2`.
- A `Transport` dialer that opens an independent duplex `Transport.Stream` to dockerd for each request.
- A ready `Context` carrying a `Docker.Capabilities` snapshot (target, API range, monotonic expiry).
- The listener: ordinary HTTP goes through `Opsmaru.Containers.Docker.Plug`, and raw streams (attach, attached exec, BuildKit `h2c`, WebSocket) go through `Docker.Raw.relay/4` with a frontend `Transport.Stream`.

`Nested.ensure/3` creates or adopts the engine instance (`security.nesting=true`, marker `user.opsmaru.containers.role=engine`) from an image that already runs dockerd. It returns the observed API range. The library never installs packages, keeps no database and opens no Incus connection of its own.

**What the library does not ship.** The 0.1.0 package contains the `Transport` behaviour but no production dialer. The exec bridge that passed qualification (`scripts/acceptance/exec_socket_bridge.ex` and `exec_socket_bridge.go`) is outside the package `files`. The library also leaves engine image selection, port forwarding and the consumer gate (its task 4.5) to the host.

**Evidence recorded by the library.** These results are recorded in `opsmaru-containers/docs/docker-live-acceptance.md`, using a Macus build's gateway with opsmaru_incus 0.2.10:

- The exec qualification gates passed: half-close in both directions, a 75 s idle events stream, independent requests during a paused 24 MiB download, cleanup after partial setup, and 8 MiB uploads and downloads.
- Six read-only differential cases passed, and the pinned CLI, Compose and Buildx checks passed.

Two issues remain open: an intermittent stdin write stall that can leave a partial upload, and BuildKit teardown reporting `:stream_failed` after a successful build.

**Upstream release 0.2.0.** `opsmaru-containers` change `add-cowboy-gateway-embedding` (upmaru/opsmaru-containers#6, released as `opsmaru_containers` 0.2.0 on 2026-11-26) adds what decisions 4 and 5 need: the split raw entry `Raw.open/3` and `Raw.run/4`, `Docker.CowboyHandler`, `Transport.CowboyStream`, the packaged `Transport.ExecBridge` with its helper source under `priv/exec_bridge`, and exchange telemetry. Two of its findings shape this design:

- The packaged `ExecBridge` is covered by scripted-session fixtures only. The live exec qualification used the acceptance copy, so Macus hardware acceptance is the first live run of the packaged dialer.
- Under OTP `:ssl`, once a TLS client sends `close_notify`, later server writes on that connection are not delivered. The library's TLS frontend therefore writes nothing after client EOF, and engine output sent after it is lost (decision 8).

**What the task 1.2 spike found (2026-11-27).** Two runs on isolated state, with a scratch server build and the pinned CLI:

- **Over the TLS gateway, Docker is unusable.** Ordinary attached commands lost all engine output while the CLI exited 0, because the CLI half-closes as soon as a stream is hijacked. The cause is in OTP: on a peer `close_notify`, `ssl_gen_statem` stops the connection (`{shutdown, peer_close}`), also on OTP master (ssl 11.7.9), and a TCP FIN beneath TLS ends it as `transport_closed`. No library or Macus change can keep writing on that connection.
- **Over an owner-private Unix socket, the half-close gate passes.** The same Cowboy handler chain on a `ranch_tcp` listener at `STATE/server/docker.sock` delivered every output byte after the client's write EOF, with and without stdin, including 1 MiB through `sha256sum`.
- **A library defect, separate from TLS.** `Docker.CowboyHandler` forwarded Cowboy's joined value for repeated request headers. BuildKit repeats `X-Docker-Expose-Session-Grpc-Method` once per method, so `docker buildx build` failed with `no local sources enabled` on both transports. With the header split back, the build passed over the socket. The fix merged as upmaru/opsmaru-containers#10 on 2026-11-26 (UTC) and is not released yet.

**`teals`.** An Elixir TLS 1.3 server on rustls (`upmaru/teals`) whose peer `close_notify` ends only the read side, released as `teals` 0.1.0 on Hex on 2026-12-03 (Hex checksum `336b8ff76fd8dc88594bd1da0f78858c50fd86092e667ad0eeb3ff814d45e922`). It runs under Cowboy as `Teals.Ranch` with `Teals.Cowboy.StreamHandler`, which gives requests the client certificate through `:cowboy_req.cert/1` and turns half-close off for WebSockets. Gates 1.4 and 1.5 ran on the release on 2026-12-03 (decisions 8 and 11).

**Direction (2026-11-27).** Docker is served on the gateway, on `teals`, as the first design intended. No interim Unix socket is built (decisions 1, 8 and 11). `teals` is released and passed gate 1.4 on 2026-12-03, so Docker now waits for the `opsmaru_incus` and `opsmaru_containers` releases (task 1.6).

**Macus today.** The server runs one Cowboy TLS 1.3 listener (default `127.0.0.1:8443`), which other machines can also use after enrolling with a token. Its certificate is ECDSA P-384 for `localhost`, `127.0.0.1` and `::1` (`Macus.Gateway.Certificate`). It serves `/runtime`, native `/1.0` and `/mcp`. Native Incus requires an enrolled TLS client certificate, and runtime and MCP require scoped bearer credentials. Incus upgrades are relayed by opsmaru_incus's Cowboy handler: it completes the upstream handshake, then casts `{:switch_protocol, headers, RawTunnel, relay}`, and `RawTunnel.takeover/7` receives the client socket and buffered bytes. The server reaches Incus through `Opsmaru.Incus.Connection.unix!` on the Swift `incus.sock`, which the flow-controlled vsock relay carries. Shares are explicit VirtioFS directories (tag `tama-shares`), read-only by default. Workload service forwarding is documented future scope.

## Goals / Non-Goals

**Goals:**

- Unmodified `docker`, `docker compose` and `docker buildx` (Docker driver) work against Macus at the library's pinned versions, through the same authenticated gateway as Incus.
- Docker access is a separately revocable credential. It never widens Incus, runtime or MCP access.
- Docker is opt-in. Enabling it never changes Incus behaviour, and a Docker failure never makes the Incus gateway unavailable.
- Containers started with `docker run` are Incus OCI application containers that Incus tooling can list, limit, snapshot and audit, whenever the native engine can run them. The nested engine runs image and build work, and the containers native cannot run yet, such as Compose projects (decision 12).
- Setup follows the Incus client model: standard client commands, no hand-written client configuration, conflicts refused, isolation through environment variables.

**Non-Goals:**

- Forwarding Docker published ports (`-p`) to macOS. This stays in the existing future scope for transparent service exposure.
- A shared image store with Incus without copies, native image pull, build or push, Swarm, plugins, or rootless and multi-tenant isolation between Docker clients.
- Native support for what the library's native engine refuses (stdin attach and TTY for the main process, published ports, user networks, named volumes on native containers, restart policies other than `no`). Those creates run in the nested engine.
- Installing dockerd inside a running instance, or building an engine image on the user's machine.
- Docker on a Unix socket, `DOCKER_HOST` path prefixes, or a second TCP port. See decision 1.
- A command that removes the engine. Its project stays an ordinary Incus project that the user can inspect or delete with `incus`.
- Any workload operation that Incus provides, or a Docker-to-Incus translation layer.
- Implementing TLS in Macus. `teals` is designed and released on its own.

## Decisions

### 1. Serve Docker on the existing gateway listener, at Docker's own paths

The Docker CLI connects to `tcp://127.0.0.1:8443` with a context that holds `ca` (the gateway certificate), `cert` and `key`. The gateway dispatches to the Docker relay exactly these requests:

- `GET` and `HEAD` `/_ping`
- any method on `/v<digits>.<digits>/…`
- `POST /grpc` and `POST /session` with `Upgrade: h2c`

Dispatch runs before the unknown-path fallback. All other paths keep their current behaviour.

- **Why this set is enough:** the pinned clients call unversioned `/_ping` only to negotiate a version, and send every later API call to a versioned path. Buildx's Docker driver and the CLI's build session dial `/grpc` and `/session` directly. None of these collide with `/1.0`, `/runtime`, `/mcp` or Incus discovery at `/`.
- **Why the same listener:** one endpoint, one TLS identity, one remote configuration and one credential lifecycle, as the user expects from Incus. The gateway already authenticates before any privileged backend access, closes revoked streams and takes over raw upgrades under Cowboy.
- **Rejected: a path prefix (`tcp://127.0.0.1:8443/docker`).** The Docker client prefixes its base path onto API calls, but `Client.DialHijack` sends `/grpc` and `/session` without it ([moby `client/hijack.go`](https://github.com/moby/moby/blob/master/client/hijack.go)), so BuildKit would escape the prefix. `Docker.Plug` also admits on `conn.request_path`, so a prefix would need a library change as well.
- **Needs `teals`:** under OTP `:ssl` this listener cannot carry Docker (decision 8). Docker routes are mounted only while the gateway runs on `teals` (decision 11).
- **Rejected: an owner-private Unix socket.** A re-spike showed it passes the half-close gate, and it was this change's design for a time. It is local-only and gives Docker a second authentication model outside gateway trust, so with `teals` removing the TLS blocker it is not built, not even as an interim.
- **Fallback: a second TLS port on the same server, identity and trust.** The task 1.2 spike found no collision or Cowboy constraint on the shared listener, so it is used only if one appears later. It would serve Docker at the root path space with no other change to this design.
- **Cost:** unversioned Docker API paths other than `/_ping` (for example a hand-written `curl /containers/json`) get the gateway's bounded unknown-path failure. Supported tools use versioned paths.

### 2. Docker access is a certificate scope

Gateway trust records a scope set for each enrolled client certificate. Existing Incus enrollments are recorded with `incus`. The Docker certificate is enrolled with `docker` only. A certificate holds one scope.

**One file per scope (task 3.2).** `incus` certificates stay in `server/trusted-certificates.json`, unchanged in shape. `docker` certificates are in `server/trusted-docker-certificates.json`. The scope is the file, not a field, because every Macus before scopes accepts unknown fields in a trust record: a `scopes` field in the shared file would make a downgraded Macus treat the Docker certificate as a full Incus client, and any field it rejects would make it trust nothing. With two files a downgraded Macus keeps its Incus clients and ignores the Docker ones. A fingerprint in both files makes trust refuse every certificate, as any other malformed store does.

**Docker tokens are bound.** A token record with `"scopes": ["docker"]` must carry `client_fingerprint`; an unbound one makes the token store malformed. The native token is unchanged, and the scope is only in the owner's record. A Macus older than scopes ignores the field, so after a downgrade it would enroll a still-unredeemed Docker token as an Incus client. The token is bound to the key the owner's `macus` just generated and is redeemed at once (task 4.2 issues it for five minutes), so this needs a downgrade inside that window, and only ever grants the owner's own new key.

**Listing.** `incus config trust list` and `remove` cover Docker certificates, so revocation uses the same command. The shared gateway answers only unrestricted client objects, so a Docker certificate is listed as an ordinary client, described as `Docker Engine API only (docker scope)` at enrollment. Gateway trust, not the listing, decides access, and an update keeps the scope.

- Docker routes require an enrolled certificate with `docker`.
- Native Incus routes require `incus`.
- Runtime and MCP keep bearer credentials.

A certificate without the required scope is refused before dispatch, with a Docker-shaped 403 on Docker routes and the existing native refusal on Incus routes.

The Swift client generates the Docker key pair (ECDSA P-384, owner-private) and enrolls the public certificate through the gateway's single-use enrollment with proof of the private key, using the local owner credential to mint the token. It then passes the files to `docker context create`. The client deletes its staged copies once Docker holds them.

- **Why:** a Docker credential grants control of the engine, not the guest's Incus. Keeping the scopes apart lets the owner revoke either one alone and attributes access-log lines correctly. An Incus certificate gains nothing from also being a Docker credential, because Incus can already exec into the engine.
- **Revocation:** Docker streams are gateway streams, so revoking the certificate closes active Docker streams within the existing revocation interval. Native exchanges recheck their own grant; Docker relays and Plug responses do not, so `Macus.Docker.Revocation` sweeps the Docker relay registry every second and cancels, with `Relays.cancel/3`, every key that is not a `Macus.Docker.Peer` gateway trust still grants `docker`: removed, expired, or unreadable from a safe store. The peer (fingerprint and DER) is the relay registry key, the raw `host_peer` and the Plug `:opsmaru_containers_peer`, so one cancel reaches every stream of a certificate.

### 3. One engine per state, in a dedicated project

- **Target:** project `macus-docker`, instance `engine`. The server creates the project once with `features.images=false`, `features.profiles=false`, `features.storage.volumes=true` and `features.networks=false`, so it uses the default project's images, profiles and networks while keeping Docker volumes apart. The engine does not appear in `incus list` for the default project.
- **Spec:** `Nested.Spec` names the pinned engine image by Incus fingerprint. It sets `boot.autostart=true` and attaches one disk device per configured share (decision 6). The image comes from a catalog entry pinned in the package, beside the appliance catalog. First setup requires the archive to be imported into the default project. The source names the exact Incus fingerprint, which is the archive’s SHA-256.
- **Image:** Debian 13 arm64 with Docker Engine 29.10.0, containerd and BuildKit (Buildx) as shipped by that Docker release, skopeo and umoci (which opsmaru-containers' native OCI engine uses to hand built images to Incus, decision 12), and the exec bridge helper at `/usr/local/libexec/opsmaru/exec-socket-bridge`. upmaru/macus-appliance builds it (its change `add-docker-engine-image`, `docs/engine-image.md`) from an exact Debian lock as a unified Incus image whose SHA-256 is its Incus fingerprint, attested and attached to a draft release tagged `docker-engine-<Docker version>-<n>`. The catalog entry is `server/priv/docker/engine.json`, compiled into the release and read by `Macus.Docker.EngineCatalog`. It records the Incus fingerprint, release asset URL and size, Docker version, helper digest and path, lock digest, source revision, workflow run and attestation. There is no fake checksum: until a measured image exists, the catalog entry is absent and Docker setup reports `unavailable`. An absent, malformed or unmeasured entry yields `unavailable`, and the engine spec's source is the pinned fingerprint alone, so no other image can be substituted.
- **Lifecycle:** `ensure/3` runs only from the owner route `POST /docker/engine` (called by `docker setup`, or by start when Docker is enabled), serialized for each target through one server process. An uncertain create or start outcome is reconciled by reading the instance, never replayed. A changed catalog fingerprint is reported as `engine image outdated` and not applied automatically. Engine replacement is future work.
- **Persistence:** `STATE/server/docker.json` (owner-private, written atomically) records `enabled`, project, instance and the catalog ID last ensured. Start reads it to decide whether to run the Docker stage. Docker images, containers and volumes live inside the engine instance on the Incus pool, so they survive restarts and runtime upgrades like any other workload.

### 4. Raw handoff under Cowboy

`Docker.Raw.relay/4` admits the request, opens the backend, completes the upstream handshake and then writes the response to the frontend itself. Under Cowboy, `switch_protocol` sends the `101` before `takeover/7` runs, so calling `relay/4` after takeover would produce two responses. Calling it before takeover is impossible, because the handler does not own the socket.

The gateway already composes Cowboy handlers. Every request enters `Opsmaru.Incus.Gateway.CowboyHandler`. It takes only native SFTP and NBD raw upgrades and passes everything else to its `fallback` handler, which today is `Plug.Cowboy.Handler` running the Phoenix router. A Docker raw upgrade (`Upgrade: tcp` on `/v1.57/…/attach`, `h2c` on `/grpc`) is not a native path, so it would fall through to Plug, which cannot take over the socket.

The library provides a narrow Cowboy adapter, `Opsmaru.Containers.Docker.CowboyHandler`, compiled only when `:cowboy_req` is loaded. It is modelled on opsmaru_incus's handler:

- It opens no listener and starts no process before a request.
- It takes a request only when the path, with any `/vX.Y` prefix stripped, matches a pinned route whose takeover is a Docker stream, an `h2c` upgrade or a WebSocket. Everything else, including ordinary Docker HTTP and detached exec start (`POST /exec/{id}/start` without `Upgrade`), goes to its required `fallback` with the body unread.
- A matched raw route without an `Upgrade` header, or sent over HTTP/2, gets a Docker-shaped 400 with no admission or dial. Cowboy cannot write Docker's hijacked `200`, and `switch_protocol` exists only on HTTP/1.1.
- It rests on a split relay entry. In one unlinked, monitored relay process, `Raw.open/3` runs host policy and admission, dials, completes the upstream handshake, and returns `{:upgrade, response, backend, tail}` or `{:http, status, headers, body}`. The handler casts `switch_protocol` with the engine's headers, and the relay calls `Raw.run/4` after `takeover/7` hands it the socket and Cowboy's buffered bytes. Cowboy writes `101 Switching Protocols` where dockerd writes `101 UPGRADED`; the headers are identical, and clients check only the status code.
- If the handler dies before the cast, or takeover misses `:handoff_timeout`, the relay closes the backend and nothing is retried.

The listener chain becomes:

1. `Opsmaru.Incus.Gateway.CowboyHandler`
2. its fallback, `Opsmaru.Containers.Docker.CowboyHandler`
3. that handler's fallback, `Plug.Cowboy.Handler`

Ordinary Docker HTTP reaches `Docker.Plug` through the router's dispatched paths.

**Per-connection identity.** The handler passes its `:host_peer` option to the host callbacks as `request.host_peer`. That option comes from the handler configuration, while the client certificate belongs to the connection. Macus therefore mounts a thin wrapper, `Macus.Gateway.DockerHandler`, in position 2. For each request it reads the presented certificate, whose key the TLS handshake proved, with `:cowboy_req.cert/1`, resolves its trust record, and calls `Docker.CowboyHandler.init/2` with `host_peer` set to that record. It delegates `upgrade` and `terminate` the same way the Incus handler delegates to its fallback. On the Plug path the router puts the same record in `conn.private[:opsmaru_containers_peer]`, so `Macus.Docker.context/1` and `authorize/2` see identical identity on both paths. A request without a resolvable Docker-scoped record never reaches `Docker.CowboyHandler`.

**Repeated headers.** The handler must forward a repeated request header as separate values. Cowboy joins them with `, `, and BuildKit's session request needs each `X-Docker-Expose-Session-Grpc-Method` value on its own. The spike found the library forwarded the joined value. The fix is upmaru/opsmaru-containers#10, released in `opsmaru_containers` 0.3.0, which Macus locks (task 1.6).

- **Why in the library, not Macus:** the takeover glue (buffer handoff, response ordering, close semantics) is the subtle part. Central Opsmaru also hosts on Cowboy. opsmaru_incus set the precedent of shipping the same-listener handler with the relay.
- **Not a full gateway module:** opsmaru_incus's `Gateway` also carries admission, policy, identity, leases and exchange telemetry for Incus. opsmaru_containers already has its own equivalents (`Admission`, `Host`, `Context`, `Plug`, `Raw`, `RawTunnel`). TLS, the listener, trust and enrollment stay in the Macus gateway. The library needs only this handler, plus telemetry events that the gateway access log can consume.

- Requests that need a raw stream but carry no `Upgrade` header (Docker's legacy raw `200` attach) get the library's Docker-shaped 400. The pinned CLI sends `Upgrade: tcp` for attach and attached exec start. The task 1.2 spike saw both taken over with `101`, so `Upgrade` is present; it did not log the header values.
- **Rejected: a separate Ranch listener with its own HTTP/1.1 parser.** That is a second public HTTP implementation, outside the gateway's existing bounds and access log.

### 5. Exec transport moves into the library

The qualified bridge becomes a packaged module, `Opsmaru.Containers.Transport.ExecBridge`, in an `opsmaru_containers` release. Its helper source and build instructions live in the library under `priv/exec_bridge`. The Macus engine image installs the helper. `Macus.Docker.context/1` returns `dialer: {ExecBridge, options}` with the helper's guest path, dockerd's socket path, per-connection `limits` within the Incus connection's `max_stream_bytes`, and a keepalive interval. It passes no `request_context`: one built inside `context/1` would be owned by that callback's short-lived process, so the relay's stream deadline bounds the stream instead.

- **Why:** central Opsmaru needs the same transport. The library already owns the qualification evidence. Macus's rules keep shared Incus mechanics in libraries, not duplicated in the host.
- **Each Docker client connection is one Incus exec operation** with its own WebSockets, each on its own `incus.sock` connection through the flow-controlled relay. There is no pooling or multiplexing. Acceptance measures whether a stalled stream delays others (task 5.4).
- **Limits fail, never truncate.** A stream that exceeds its input or output limit fails with a Docker-shaped error. Large image pulls, `docker cp` and build contexts must fit the configured limits, and acceptance records the values used.
- **Evidence:** the packaged module has fixture coverage only (Context). Macus hardware acceptance (task 5.3) is its first live run, and it is reported to the library as consumer acceptance.

### 6. Bind mounts map through explicit shares

`map_bind_source/2` accepts an absolute, normalized macOS path only when it lies inside a configured share, and returns the share's guest path: the source `/Users/me/src/app` inside the share `src` at `/Users/me/src` maps to `/mnt/tama-shares/src/app`. The engine instance receives each share as an Incus disk device whose source and path are both the share's guest mount `/mnt/tama-shares/<name>`, read-only when the share is. So `docker run -v "$PWD":/app` works unchanged when `$PWD` is inside a share.

- **One mapping for both engines.** The library uses the mapped path in the nested engine's bind and as the Incus disk source of a native container (upmaru/opsmaru-containers#11, "Binds": the source as the native project's Incus server sees it). The guest path is the only path both see. `docker inspect` therefore reports the guest path as the mount source, for nested and native containers alike.
- **Resolved on the host.** The server runs on the Mac that owns the shares, so it resolves the source's symbolic links on the host filesystem. The deepest existing ancestor of a source that does not exist yet must also resolve inside the share.
- Paths outside every share, symlinks that leave a share, and relative or non-normalized sources are denied. The library returns a Docker-shaped error naming the share requirement.
- A read-only share stays read-only. Writes fail inside the container with the kernel's read-only error. The policy cannot upgrade a share's access.
- Adding or removing a share keeps its existing runtime rules. The next `ensure` brings the engine's disk devices in line. Native containers keep the devices they were created with.
- Named volumes use the library's existing policy: local-driver bind options and custom drivers are refused. Native creates refuse named volumes.

### 7. Readiness is cached per target and refreshed on demand

The server keeps one `Docker.Capabilities` snapshot per target with a 10 s monotonic expiry. On a Docker request with an absent or expired snapshot, one single-flight refresh calls `Nested.readiness/2` with a bounded deadline. Concurrent requests wait on that refresh, up to their admission deadline.

An unready engine, a guest that is not ready, or a missing engine produces a Docker-shaped `503` with a message naming the state (`engine stopped`, `runtime not ready`, `engine missing`). Admission never reaches the backend without a fresh snapshot.

A fresh snapshot can still be stale if the engine stops outside Macus (for example `incus stop macus-docker/engine`). Three rules bound that window to one request:

- Macus's own lifecycle calls clear the snapshot.
- A dial failure, or an engine failure before any response byte reaches the client, invalidates the snapshot and triggers the single-flight refresh.
- The failing request gets the Docker-shaped 503 for the state the refresh observes, and is never replayed.

Later requests are refused by admission, without dialing, until a refresh sees a running engine. The relay's existing "honest upstream failure before commitment" behaviour makes this safe: nothing was sent to the client yet.

### 8. Half-close comes from `teals`

Docker clients half-close hijacked streams. `docker exec -i … < file` and `docker cp` depend on the client's write EOF reaching dockerd while output keeps flowing back. The pinned CLI also half-closes as soon as a stream is hijacked when there is no stdin, so ordinary `docker run` and `docker exec` depend on it too. The frontend must treat the client's write EOF as read EOF while keeping its own write side open, and must shut down only its write side on backend EOF.

**OTP `:ssl` fails this (task 1.2).** It stops the connection on a peer `close_notify` (`ssl_gen_statem` handles the alert as `{stop, {shutdown, peer_close}}`), and the code is the same on OTP master (ssl 11.7.9). A TCP FIN beneath TLS ends the connection as `transport_closed`. Through a scratch gateway, the pinned CLI lost all engine output after its write EOF: `docker exec -i` with redirected stdin, `docker exec` without `-i`, and `docker run` with and without `-i`. Each returned 0 bytes to the client and ended `caller_closed`, while the CLI exited 0. The same commands run on the engine directly worked.

**The relay path itself works** when the transport half-closes: the same handler chain over a Unix socket delivered every output byte after the client's write EOF, with and without stdin.

**`teals` passes (task 1.4, 2026-12-03).** It reports the peer's `close_notify` as read EOF and keeps writing. A scratch gateway on `teals` 0.1.0, with the gateway's generated certificate as the context's CA, served the pinned CLI 29.10.0 against the real engine. Seven cases passed in each of three runs: `docker exec -i` with redirected stdin, `docker exec` without stdin, `docker run --rm` with and without `-i`, 1 MiB of stdin through `sha256sum`, an output-only `docker attach`, and `docker run`'s exit code. BuildKit builds passed three of three. The library's `Transport.CowboyStream` needed a spike-only patch to read `teals` messages, treating read EOF as one direction (task 1.6), and BuildKit used the unreleased repeated-header fix (task 1.3).

### 9. Client setup mirrors Incus client setup

`macus docker setup` runs these steps in order, and `macus start --docker` runs them as its last stage:

1. Read the runtime status. Refuse when the runtime is not ready, and never boot it. Refuse when the gateway does not run on `teals`, naming the setting (decision 11).
2. `POST /docker/engine`.
3. Find `docker` (on `PATH` or `--docker-cli`). Install the official Homebrew `docker` formula only when it is missing and Homebrew exists.
4. Enroll the Docker certificate.
5. Create or reuse the context.
6. Verify with `docker --context NAME version --format '{{.Server.APIVersion}}'`.

- **Context rules:** the default name is `macus` (`--docker-context NAME`). An existing context with the same endpoint and a still-enrolled certificate is reused. With the same endpoint and a non-enrolled certificate, the TLS material is replaced with `docker context update`. A different endpoint is a conflict, and the existing context is preserved. `docker context use` runs only with `--docker-set-default`. `DOCKER_CONFIG` selects the configuration directory, and macus never edits `config.json`.
- **Compose and Buildx:** setup reports whether the CLI finds `compose` and `buildx`. When either is missing, Homebrew exists and no explicit `--docker-cli` was given, setup installs the `docker-compose` or `docker-buildx` formula and links its plugin binary into `$DOCKER_CONFIG/cli-plugins`, only when no plugin of that name exists there. A link is plugin installation, not configuration. An existing plugin is never replaced. An explicit `--docker-cli` marks an isolated or caller-managed client, as `--incus` does for Incus: setup then never runs Homebrew for the CLI or its plugins, and only reports missing plugins.
- **Versions:** the gateway does not refuse other CLI versions. Admission negotiates within the engine's API range. Status and doctor report the CLI, Compose and Buildx versions and say when they differ from the qualified pins. Acceptance covers only the pinned versions.
- **Environment:** doctor warns when `DOCKER_HOST` or `DOCKER_CONTEXT` is set to something other than the Macus context, because either one bypasses it.

### 10. Failure isolation

The Docker dispatch, engine lifecycle and readiness refresh run under their own supervisor. A crash, a missing catalog entry, a bad `docker.json` or an engine failure produces Docker-shaped failures only. Incus, runtime and MCP routes are unaffected. When Docker is disabled, the dispatch returns a Docker-shaped `503` (`docker not set up`) to an authenticated Docker-scoped caller, and the unknown-path failure to anyone else.

### 11. The gateway moves to `teals`

The gateway stays one Ranch listener on the same port, certificate files, trust store, ALPN `http/1.1` and TLS 1.3. On `teals` it is `Teals.Ranch` with `cowboy_clear` and the `teals` stream handler, in client mode `verify: :request`, which accepts any certificate or none and leaves trust to the gateway, as the `verify_fun` does today. `:cowboy_req.cert/1` and `Plug.Conn.get_peer_data/1` keep returning the certificate.

- **Selected by configuration.** A `transport` setting in `server/gateway.json`, `teals` or `ssl`, is read at server start. It defaults to `teals` (Zack, 2026-12-05: OTP `ssl` breaks Docker and stalls OTP clients' closes), and `ssl` remains for an operator key `teals` refuses. Docker requires `teals`.
- **Incus behaviour is preserved.** WebSockets still end when the client sends `close_notify`, because the stream handler turns half-close off for them. Native SFTP and NBD tunnels gain half-close only with an `opsmaru_incus` release whose raw relay reads the transport's message tags, treats read EOF as one direction, and no longer cuts the open direction at its fixed drain deadline while traffic flows.
- **Libraries first.** `teals`, that `opsmaru_incus` release, and an `opsmaru_containers` release whose `Transport.CowboyStream` handles `teals` messages are released before Macus depends on them. The library changes also work on `ssl`.
- **Revocation** keeps its 5 s bound for every kind of stream, so `teals`'s `close_timeout` is set inside it.
- **Certificates `teals` cannot use (task 1.5).** `teals` takes server keys on ECDSA P-256 or P-384, Ed25519, or RSA of 2048 to 4096 bits, and refuses others when it builds its configuration. Macus accepts operator keys on P-521 and RSA of any size, so such an operator certificate cannot serve on `teals`. A client certificate on P-521 reaches the gateway as no certificate, because the client finds no signature scheme the server asks for and sends none, and an RSA key under 2048 bits fails the handshake. OTP `:ssl` accepts both today. Selecting `teals` is therefore refused for an operator key it cannot use, naming the key, and enrolled certificates it cannot verify are reported before the switch, because those clients would lose access. A server configured for `teals` with such a key fails its gateway preflight rather than falling back to `ssl`.
- **Rollback** is setting `ssl` and restarting. Trust, certificates and configuration are unchanged. Docker is then unavailable until `teals` is selected again.

### 12. Containers run natively on Incus; the nested engine keeps images and builds

Containers run as Incus OCI application containers through the native engine of `opsmaru_containers` (upmaru/opsmaru-containers#11, change `add-native-oci-engine`). Docker's image work has no Incus equivalent, so the nested engine stays the image store and build engine, and it also runs the containers the native engine cannot. This replaces the earlier non-goal "a native OCI engine on Incus application containers": the owner decided on 2026-12-05 that Docker containers run directly on Incus, and that the nested engine is only for builds.

- **Native project.** `macus-containers`, separate from the engine's `macus-docker` as the library requires, through the same Incus connection, owner and identity. The server creates it with `features.images=true` (handed-off images live there), `features.profiles=true`, `features.storage.volumes=true` and `features.networks=false`. Its `default` profile has a root disk on the default pool with `size=1GiB` and an `eth0` NIC on the default project's bridge. The guest's ZFS pool reserves each root up front when `volume.zfs.reserve_space` is set, so the root size is bounded; a container that needs more sets `--storage-opt size=` or the owner edits the profile with `incus`.
- **Choice: native when eligible, nested otherwise.** `Macus.Docker.select_engine/2` returns `:native` for a `POST /containers/create` that `Opsmaru.Containers.Native.eligibility/1` accepts and that carries no `com.docker.compose.project` label, and `:nested` for every other create: Compose projects, `-it`, `-p`, an explicit platform override, user networks, named volumes and anything else the native engine cannot honour. The owner chose this on 2026-12-05 so that every Docker workflow keeps working while the native engine grows. Compose containers are ineligible today because Compose always attaches a project network; the label rule keeps a project in one engine even if one of its services would be eligible. The choice is made once at create and recorded by the engine that owns the container, so later routes follow it. Activating native Compose requires a verified Hex release with the corresponding project placement and workload support.
- **Owner-local Compose placement.** The private schema-1 Docker record may carry a `compose_placements` object from exact Compose project names to `native` or `nested`. An existing record may omit it. Setup validates the record before contacting Incus and preserves the field across ensure operations. This persistence alone leaves all Compose creates nested. Enrollment and activation will use the verified library's whole-project admission separately.
- **Native Compose enrollment.** After the qualified library is pinned, `macus docker compose enroll [PREFIX]` uses an owner-authenticated runtime operation to reserve a fresh, generated project name. It prints the name for `docker compose -p NAME`. The first release enrolls fresh names because a cancelled Docker create can still complete after the client disconnects. It has no operation to move an existing project between engines. Enrollment verifies both engines' resource inventories and the native target, persists the exact name, and publishes fresh readiness before returning it. The same target lock covers enrollment and all three Compose create routes. Ensure and enrollment share the existing engine state writer.
- **Qualified native target.** The native target uses the existing default-project Linux bridge registry, the owned restricted workload project, the profile's verified ZFS pool, and the inherited bridge's observed IPv4 address for `host-gateway`. Registry permissions allow managed NICs, guest proxy devices and only disks the owner has configured through Macus shares. A target with incompatible existing resources or unqualified permissions cannot enroll a project. A saved native placement survives unavailable readiness and refuses creates until the target can be verified again. Mac-side localhost forwarding has its own qualification in `add-docker-published-ports`.
- **Images.** Pull, build, tag, push, image listing and BuildKit go to dockerd. A native create hands the image from dockerd to the native project once per image ID (skopeo and umoci in the engine image, decision 3). A scheduled `Native.prune_images/2` under the Docker supervisor removes Incus copies no native instance uses, and `Native.reap/2` removes stopped `--rm` containers whose client went away.
- **Init shim.** Every native container runs the library's init shim. The Macus release builds it for linux/arm64 with the pinned Go toolchain from the locked package's `priv/native_init`, checks its SHA-256 against the library's list, ships it in the release and records the digest in `macus-build.json`. `Native.Target.new/3` reads it once at server start. A missing or unlisted shim leaves the native engine unavailable. The server logs why and allows nested fallback when it confirms there is no Macus-owned native project. A state with a Macus-owned native project requires a verified shim before Docker can serve requests, so an incomplete installation cannot hide existing native names or let the nested engine reuse them.
- **Creates and renames are serialized per target.** Names are unique across engines, so the Docker router serializes `POST /containers/create` and `POST /containers/{id}/rename` per target through one server process, as engine lifecycle calls are.
- **Library release.** Macus locks `opsmaru_containers` 0.4.0 from Hex. Task 3.10 wires its native engine into Macus. Hardware acceptance (task 5.3) verifies native containers and the workflows that stay nested.
- **Visibility.** A nested container does not appear in `incus list`. `docker inspect` and `docker ps` show both engines, and `docs/docker.md` lists what sends a create to the nested engine, so a user who wants a container on Incus knows which flags to drop.
- **Rejected: native only, refusing the rest.** It matched the library's no-fallback default, but would break `docker run -it`, `-p` and Compose until the native engine supports them.

## Risks / Trade-offs

- **[Intermittent stdin write stall]** → It is open in the library. Large uploads can fail with `502` and leave partial destinations. Acceptance records every upload trial with fresh destinations, and `docs/docker.md` states the limitation until the library closes it.
- **[Shared listener load]** → Long BuildKit and log streams share the gateway listener's acceptor pool and connection limits with Incus. Acceptance runs Docker streams concurrently with Incus exec, and records connection limits and latency.
- **[Library API dependency]** → Decisions 4 and 5 need `opsmaru_containers` 0.2.0, which is released. BuildKit also needs the repeated-header fix (upmaru/opsmaru-containers#10), released in 0.3.0. Macus locks that release rather than carrying a fork (tasks 1.3 and 1.6).
- **[Library releases]** → Resolved on 2026-12-04 (task 1.6): Macus locks `opsmaru_incus` 0.2.11, `opsmaru_containers` 0.3.0 and `teals` 0.1.0 from Hex. Before 0.2.11, selecting `teals` broke Incus file transfer (in the task 1.4 spike an `incus file push` forwarded nothing and ended idle after 60 s); with its relay, transfers up to 64 MiB passed on `teals`.
- **[Lingering HTTP connections on `teals`]** → Cowboy's HTTP/1.1 loop does not know `teals`'s read-EOF message. A client that sends `close_notify` after its last request leaves the gateway's socket in `CLOSE_WAIT` until Cowboy's request timeout, and Cowboy logs the message as stray. In the spike, 20 sockets left this way cleared within 15 s. The fix belongs in `teals` and is not reported there yet. The conformance suite checks that connections close.
- **[New TLS stack under all gateway traffic]** → Incus, runtime, MCP and Docker move off OTP `:ssl` together. The `ssl` setting stays for rollback, and the gateway conformance suite runs on both.
- **[Native code]** → A fault in `teals`'s native code stops the whole server, not one connection.
- **[Revoking raw streams]** → After takeover, a raw relay runs in a library-owned process that holds the connection. The task 1.2 spike found that killing the Cowboy request process did not end it. Macus needs a handle from `opsmaru_containers` before task 3.2.
- **[CLI version drift]** → Homebrew's `docker` formula moves faster than the pins. Negotiation keeps it working within the API range, and status reports the drift. Acceptance remains pin-specific.
- **[Native differences]** → Native containers always run under an init, keep logs inside the container's root disk and store each image a second time in Incus. Creates with `-it`, `-p`, user networks or named volumes run nested and do not appear in `incus list`. `docs/docker.md` lists both.
- **[No port forwarding]** → `-p` publishes inside the engine only. Documentation says so prominently, and service exposure stays future scope.

## Migration / Rollback

1. Pass the gates (tasks 1.4 and 1.5) and take the library releases (tasks 1.3 and 1.6).
2. Ship the server with the `transport` setting defaulting to `teals`; the whole server suite, including the gateway conformance tests, passes on it. An existing state whose operator key `teals` refuses fails its start with a message naming `--transport ssl`.
3. Accept Incus, runtime and MCP behaviour on `teals` before Docker (task 5.3).
4. Enable Docker. It is opt-in and has no effect on states that do not enable it.
5. Take the `opsmaru_containers` release with the native engine. New containers then run natively; containers created in the nested engine before it stay there until removed.

Disabling Docker means removing the context with `docker context rm` and revoking the certificate. The engine project stays as Incus data and is never deleted by Macus. Removing the `docker.json` record turns the start stage off. Setting `transport` back to `ssl` removes the Docker routes. Downgrading the package leaves the project as an ordinary Incus project.

## Open Questions

None at present.
