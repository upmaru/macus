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
- [ ] 1.3 Spike: is the root CA key in the login Keychain reachable from the headless server launchd job? Can the job bind `127.0.0.1:443` and `[::1]:443` unprivileged on macOS 26? Record the results in the design.
- [ ] 1.4 Server:
  - the gateway signing key and signer conforming to `gateway-assertions`, tested against ExOS's shared vectors,
  - an `exos.sock` client on Mint (design decision 10) that never retries a sent request;
  - a Phoenix Channels V2 client on `mint_web_socket` over `exos.sock`, with join replies, heartbeat, capped reconnect and rejoin from the last cursor;
  - removal of client-supplied `exos-*` headers and trailers;
  - the canonical host for each API (`incus.<domain>`, `docker.<domain>`) signed and sent whatever the entry point;
  - inline body digests and the signed end record for chunked streams under `gateway-assertions`, with a refusal of larger and streamed bodies until upmaru/exos#71 has passed.

  Tests with a fixture router that verifies assertions and end records and rejects forged and expired ones.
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
- [ ] 1.8 Server: recover `activity:{target}` after exOS removed journal entries (upmaru/exos#70). exOS answers `activity_gap` with `pruned_through`, either refusing a join or as a `gap` push before it closes the topic, and `Macus.ExOS.Channels` drops `pruned_through` from a refused join today. Keep it in both cases, discard the view built from the earlier events, and join again after `pruned_through` with a fresh assertion. Submit nothing. Do this before 2.2 relays the topic. Verification: fixture tests of a refused join, a push on a joined topic with and without a cursor, a second gap during recovery, and zero submissions.

## 2. Stage 1: agent operations and live data through exOS

- [ ] 2.1 MCP:
  - `search` asks Macus's index and exOS `POST /catalog/search` on every call, each with the full limit, and returns host results first, then exOS results, each in its own order and labelled by source (design decision 11);
  - `execute` forwards exOS operations to `POST /executions` and reports denial, `needs_approval` and failure truthfully;
  - host operations stay local.
- [ ] 2.2 Using the 1.4 Channels client, `/live` workload topics relay `workloads:{target}`, `workload:{target}:{project}/{name}` and `activity:{target}`. The two workload topics join with `workloads.read` assertions. For activity, sign `executions.read` for the same principal and target with `api_version` set to `"1"`. Verify that exOS denies access without a current `read_own` grant. On exOS restart, resubscribe and send a fresh snapshot.
- [ ] 2.3 Container DNS records from exOS channels instead of Incus.
- [ ] 2.4 `exos_unavailable` tool errors, and search results that report exOS as unavailable.
- [ ] 2.5 Run fixtures for every scenario in `exos-relay` “Workload operations through exOS” and “Live data from exOS Channels” and the stage 1 acceptance scenarios. Count submissions across a lost reply, denial, provider withdrawal and a gateway restart.
- [ ] 2.6 Hardware acceptance on Apple Silicon, isolated state, explicit opt-in:
  - discover `incus_instance_create` through MCP. Deny one request. Record the pending execution ID for a separate request and approve its exact plan with `start: true`. Disconnect after native submission. Recover status by target and execution ID and resume progress from the last cursor. Correlate the journal, dispatch and native operation. Verify zero native submissions for denial and one for success.
  - verify the running container in `/live` and workload DNS. Refuse agent exec, stop, delete and writes via direct MCP, native Incus or Docker with no additional mutation.
  - stop exOS. Check `exos_unavailable` for workload execution, local search results with the exOS source unavailable, working host operations and `/runtime`, unavailable workload topics and `SERVFAIL` for feed-dependent names.
  - exercise restart and a broken-release rollback through the host runtime. Verify workload continuity, fresh admission, journal gap, live snapshots and DNS recovery without replay or fallback.
  - after recovery, have the owner stop and delete the test container through the existing gateway port with separate native credentials. Verify attributed `ungoverned_change` events, live removal and DNS withdrawal. Retain a redacted hardware record.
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
  - build context and image load with end records;
  - interrupted upload;
  - Docker `exos_unavailable`;
  - an interrupted create is not replayed.
- [ ] 3.6 Hardware acceptance, isolated state, explicit opt-in:
  - `docker run`, attach, exec, build, Compose up and down;
  - a published port on `localhost`;
  - a bind mount from a share, on both the Unix socket and `docker.macus.internal`;
  - stop exOS and repeat the stage 1 outage checks. Verify Docker 503 with `exos_unavailable` on the gateway port, Unix socket and named endpoint. Restart exOS. Check workload continuity, renewed admission, the journal gap and no replay of interrupted writes.
- [ ] 3.7 After 3.6 passes, remove `Macus.Docker` except forwarding and the context, `Macus.Gateway.DockerHandler`'s engine use, and the `opsmaru_containers` dependency.
- [ ] 3.8 Before switching Docker to exOS, check whether its instances stay in the Incus projects `macus-docker` and `macus-containers`. Macus.app withholds start, stop and restart by these names (`allow-app-instance-actions`). If a name changes, tell `upmaru/opsmaru-desktop` first, so the app never offers these actions for Docker's instances.

## 4. Stage 3: native /1.0 through exos-incus-gateway and removal

- [ ] 4.1 Relay `/1.0` and discovery from the gateway port and `incus.macus.internal` through `exos.sock` to `exos-incus-gateway`, with `incus.native` assertions and certificate fingerprints. Upgrades are byte-copied. Macus.app keeps using `/1.0` for its instance terminal, for a confirmed start, stop or restart (`allow-app-instance-actions`) and for the confirmed creation of one instance (`allow-app-instance-creation`). Design decision 10 still holds for what the app watches: that comes only through `/live`.
- [ ] 4.2 Relay trust token issue and certificate revocation to exOS as the owner. Export existing gateway-trusted certificates to exOS once before removal.
- [ ] 4.3 `macus client setup` registers `https://incus.macus.internal` when names are available. Doctor reports pins that no longer match.
- [ ] 4.4 Fixture tests:
  - untrusted certificate;
  - migration and image-copy peers handled by exOS;
  - image import with end records;
  - `exos_unavailable` in Incus error shape.
- [ ] 4.5 Hardware acceptance, isolated state, explicit opt-in:
  - `incus list`, exec, console, file push and pull, image import and export, snapshot, and migration to another host, by name and on the gateway port;
  - correlate one owner read on `incus.macus.internal` with a routed journal request and outcome and zero governed executions. Refuse an agent credential before Incus access.
  - stop exOS and repeat the MCP and Docker checks. Verify Incus 503 with `exos_unavailable` by name and on the gateway port. Check that workloads continue and no request uses a direct path.
  - start, stop and restart a test instance from Macus.app, each after its confirmation. Verify one state request for each and the change in `/live`. Repeat with exOS stopped. Verify 503 with `exos_unavailable`, an unchanged instance and no second request from the app, also after exOS returns.
  - create one test instance from Macus.app after its confirmation, once the pinned desktop has the form. Verify one `POST /1.0/instances` and the new instance in `/live`. Repeat with exOS stopped. Verify 503 with `exos_unavailable`, no new instance and no second request from the app, also after exOS returns. If exOS refuses the creation or its image source, verify that the app shows the refusal and sends nothing else.
  - recover a broken exOS release by root rollback through `/runtime`. Verify admission on all three surfaces, journal continuity with the outage gap recorded, no replay and preserved Incus data.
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
