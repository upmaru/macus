# Tasks

The exOS side is `add-routed-workload-providers` in upmaru/exos, building on upmaru/exos#5, #9 and #10. Each stage starts only when the exOS work it needs has landed. Each stage removes its old path only after its hardware acceptance passes.

## 1. Foundation: transport, assertions, names (no surface switched yet)

- [ ] 1.1 Guest helper (`macus-appliance`):
  - flow-controlled listener on vsock 8446, admitting only CID 2, connecting to `/run/exos-router/router.sock`;
  - health advertises it;
  - read-only inventory endpoint;
  - the gateway public key written from the seed.

  Python unit tests for peer refusal, listener failure and inventory refusal of other requests.
- [ ] 1.2 Swift:
  - `exos.sock` on the flow-controlled relay;
  - exOS readiness in health and status (`ready`, `starting`, `unavailable`, `incompatible`);
  - upgrade inventory read from the guest helper, with `RelayIncusQuery` kept until stage 3.

  Fixture-guest tests for stalled streams, half-close and an old appliance.
- [ ] 1.3 Spike: is the root CA key in the login Keychain reachable from the headless server launchd job? Can the job bind `127.0.0.1:443` and `[::1]:443` unprivileged on macOS 15 and 26? Record the results in the design.
- [ ] 1.4 Server:
  - the gateway signing key and signer conforming to `gateway-assertions`, tested against ExOS's shared vectors,
  - an `exos.sock` client on Mint (design decision 10) that never retries a sent request;
  - a Phoenix Channels V2 client on `mint_web_socket` over `exos.sock`, with join replies, heartbeat, capped reconnect and rejoin from the last cursor;
  - removal of client-supplied `exos-*` headers and trailers;
  - the canonical host for each API (`incus.<domain>`, `docker.<domain>`) signed and sent whatever the entry point;
  - inline body digests and signed trailers for chunked streams under `gateway-assertions`.

  Tests with a fixture router that verifies assertions and trailers and rejects forged and expired ones.
- [ ] 1.5 Server:
  - root CA and control-name leaves;
  - the `:443` SNI listener with `unrecognized_name` refusal, and `421` when a request's host differs from the SNI name;
  - `macus.internal` serving `/runtime`, `/mcp` and `/live`;
  - the port-in-use report.

  The gateway port is unchanged.
- [ ] 1.6 DNS (with `add-container-dns`):
  - reserve control labels and answer `127.0.0.1` as each endpoint activates per design decision 8;
  - the `<instance>.default.<domain>` alias;
  - reserved-label precedence and shadowing in status and doctor.
- [ ] 1.7 Run `Integration/scripts/check.sh` and strict OpenSpec validation.

## 2. Stage 1: agent operations and live data through exOS

- [ ] 2.1 MCP:
  - `search` asks Macus's index and exOS `POST /catalog/search` on every call, each with the full limit, and returns host results first, then exOS results, each in its own order and labelled by source (design decision 11);
  - `execute` forwards exOS operations to `POST /executions` and reports denial, `needs_approval` and failure truthfully;
  - host operations stay local.
- [ ] 2.2 Using the 1.4 Channels client, `/live` workload topics relay `workloads:{target}`, `workload:{target}:{project}/{name}` and `activity:{target}`. The two workload topics join with `workloads.read` assertions. For activity, sign `executions.read` for the same principal and target with `api_version` set to `"1"`. Verify that exOS denies access without a current `read_own` grant. On exOS restart, resubscribe and send a fresh snapshot.
- [ ] 2.3 Container DNS records from exOS channels instead of Incus.
- [ ] 2.4 `exos_unavailable` tool errors, and search results that report exOS as unavailable.
- [ ] 2.5 Fixture tests for every scenario in `exos-relay` "Workload operations through exOS" and "Live data from exOS Channels".
- [ ] 2.6 Hardware acceptance on Apple Silicon, isolated state, explicit opt-in:
  - an agent creates, runs and deletes an instance through exOS, and the journal records it;
  - `/live` reflects it;
  - stopping exOS yields `exos_unavailable` while host operations work;
  - restarting exOS resumes.
- [ ] 2.7 After 2.6 passes, remove `Macus.Dex.IncusExecutor`, `Macus.Dex.NativeExecutor`, `Macus.MCP.IncusHost` and the `/live` Incus observers.

## 3. Stage 2: Docker through exos-containers-gateway

- [ ] 3.1 Relay Docker routes from three entry points through `exos.sock` to `exos-containers-gateway`, with `docker.engine` assertions:
  - the gateway port;
  - `docker.macus.internal`, with the fingerprint;
  - the Mac Unix socket, as the owner.

  Attach and exec hijacks are byte-copied.
- [ ] 3.2 Provision the shared-folder path table to exOS on share changes and on exOS readiness. Refuse bind mounts until it is accepted.
- [ ] 3.3 Published-port forwarding follows exOS publication events, with resync after a gap, through vsock 8445.
- [ ] 3.4 Docker TLS context for `docker.macus.internal` with the Macus root CA. The default context stays the Unix socket.
- [ ] 3.5 Fixture tests:
  - build context and image load with trailers;
  - interrupted upload;
  - Docker `exos_unavailable`;
  - an interrupted create is not replayed.
- [ ] 3.6 Hardware acceptance, isolated state, explicit opt-in:
  - `docker run`, attach, exec, build, Compose up and down;
  - a published port on `localhost`;
  - a bind mount from a share, on both the Unix socket and `docker.macus.internal`;
  - exOS stopped and restarted.
- [ ] 3.7 After 3.6 passes, remove `Macus.Docker` except forwarding and the context, `Macus.Gateway.DockerHandler`'s engine use, and the `opsmaru_containers` dependency.

## 4. Stage 3: native /1.0 through exos-incus-gateway and removal

- [ ] 4.1 Relay `/1.0` and discovery from the gateway port and `incus.macus.internal` through `exos.sock` to `exos-incus-gateway`, with `incus.native` assertions and certificate fingerprints. Upgrades are byte-copied.
- [ ] 4.2 Relay trust token issue and certificate revocation to exOS as the owner. Export existing gateway-trusted certificates to exOS once before removal.
- [ ] 4.3 `macus client setup` registers `https://incus.macus.internal` when names are available. Doctor reports pins that no longer match.
- [ ] 4.4 Fixture tests:
  - untrusted certificate;
  - migration and image-copy peers handled by exOS;
  - image import with trailers;
  - `exos_unavailable` in Incus error shape.
- [ ] 4.5 Hardware acceptance, isolated state, explicit opt-in:
  - `incus list`, exec, console, file push and pull, image import and export, snapshot, and migration to another host, by name and on the gateway port;
  - a broken exOS release recovered by root rollback through `/runtime`, with Incus data preserved;
  - the upgrade inventory check with exOS down.
- [ ] 4.6 After 4.5 passes:
  - remove `Macus.Proxy` with its trust, enrollment and access log, `Macus.Incus.Coverage`, `Macus.Incus.Evidence` and their Mix tasks, and the `opsmaru_incus` dependency;
  - remove `incus.sock`, its daemon relay and `RelayIncusQuery`, and the guest vsock 8443 bridge;
  - add the release check that neither library is bundled.
- [ ] 4.7 Update `openspec/config.yaml` context, README, `docs/architecture.md`, `docs/api.md`, `docs/server.md` and `docs/development.md` for the exOS path. Propose any AGENTS.md wording to the owner without editing it.

## 5. Previews (after exOS ships exos-caddy)

- [ ] 5.1 Sign the ingress intermediate from `GET /ingress/ca/csr` with name constraints, and install it with `PUT /ingress/ca`.
- [ ] 5.2 Follow `exos-caddy` lease events:
  - answer preview names with `127.0.0.1`;
  - pass their SNI through `exos.sock` undecrypted;
  - refuse names at or under reserved labels;
  - withdraw names within one resync.
- [ ] 5.3 Hardware acceptance:
  - an agent publishes and withdraws a preview through `/mcp`;
  - a browser that trusts the root reaches it;
  - a forged control-name certificate from the ingress is rejected.

## 6. Coordination

- [x] 6.1 `add-container-dns`: record sources from exOS, the precedence rule, the default-project alias, control and preview names answering `127.0.0.1`. Agree on the edits with that change before stage 1 implementation. See [DNS decision 10](../add-container-dns/design.md) and [staged DNS requirements](../add-container-dns/specs/container-dns/spec.md).
- [ ] 6.2 `add-local-ingress` (branch `feature/local-https-ingress`, not edited here): ask its author to adopt:
  - the `:443` SNI passthrough instead of its own macOS listener;
  - the Macus intermediate CA instead of Caddy's own local CA;
  - route writes only through `exos-caddy`;
  - the name precedence.
- [x] 6.3 Keep the vsock port, socket path, scopes, Channel topics, header and trailer names, and the `exos_unavailable` code in agreement with exOS `add-routed-workload-providers`. See the [contract comparison and open dependencies](evidence/task-6.3-exos-agreement.md).
- [ ] 6.4 Before archiving, reconcile the superseded requirements listed in design decision 9 against the archived text of those changes, as `MODIFIED` or `REMOVED` deltas.
