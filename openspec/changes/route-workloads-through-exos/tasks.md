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

  The code and tests are in place ([evidence](evidence/task-1.2-host-relay.md)). exOS serves the [readiness route](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/docs/router.md#readiness) of design decision 13. Open: a run on a real appliance with a real router.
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
- [x] 1.8 Server: recover `activity:{target}` after exOS removed journal entries (upmaru/exos#70). exOS answers `activity_gap` with `pruned_through`, either refusing a join or as a `gap` push before it closes the topic, and `Macus.ExOS.Channels` drops `pruned_through` from a refused join today. Keep it in both cases, discard the view built from the earlier events, and join again after `pruned_through` with a fresh assertion. Submit nothing. Do this before 2.2 relays the topic. Verification: fixture tests of a refused join, a push on a joined topic with and without a cursor, a second gap during recovery, and zero submissions. [Evidence and what is still missing](evidence/task-1.8-activity-gap.md).

## 2. Stage 1: agent operations and live data through exOS

- [ ] 2.1 MCP:
  - `search` asks Macus's index and exOS `POST /catalog/search` on every call, each with the caller's limit (exOS returns at most 10), and returns host results first, then exOS results, each in its own order and labelled by source (design decision 11);
  - `execute` forwards exOS operations to `POST /executions` and reports denial, a create that waits for approval and failure truthfully;
  - host operations stay local;
  - an exOS request carries the scopes of `exos-relay` “Scopes signed for agents” and never the token's own (2.8).
  - Done, with fixtures: `search`, and `execute` of the three instance reads, with the wait for an execution that has not ended. [Evidence](evidence/task-2.1-agent-reads.md). The route stays `direct`, so no installed Macus uses it, and nothing has run against a real exOS.
  - Done, with fixtures: `execute` of `incus_instance_create` with its idempotency key, up to an execution that waits for approval, and how it ended. [Evidence](evidence/task-2.1-agent-creates.md).
  - Open: the owner's approval (2.11). exOS has [specified the approval route](https://github.com/upmaru/exos/blob/91e7f0c000a3b5566ed22e5a76ca8636f7495862/openspec/changes/add-governed-incus-providers/specs/governed-provider-execution/spec.md) with its [body and answers](https://github.com/upmaru/exos/blob/91e7f0c000a3b5566ed22e5a76ca8636f7495862/openspec/changes/add-governed-incus-providers/design.md#5-prepare-approve-and-submit-one-exact-plan), and not built it. The route must not be switched before that, because no create could run.
- [ ] 2.2 Using the 1.4 Channels client, `/live` workload topics relay `workloads:{target}`, `workload:{target}:{project}/{name}` and `activity:{target}`. The two workload topics join with `workloads.read` assertions. For activity, sign `executions.read` for the same principal and target with `api_version` set to `"1"`. Verify that exOS shows no execution of its own without a current `read_own` grant. On exOS restart, resubscribe and send a fresh snapshot. After an activity gap, discard the view, read a new snapshot and join after its sequence. Allow `GET /executions` in `Macus.ExOS.Agent` with `executions.read`. For a fresh view, read all pages of the [snapshot](https://github.com/upmaru/exos/blob/91e7f0c000a3b5566ed22e5a76ca8636f7495862/docs/execution-intake.md#read-a-snapshot), each with a fresh assertion, and join after the sequence that it names. On `snapshot_expired`, discard the pages and start again.
  - Done, with fixtures: `activity:{target}` (upmaru/exos#70), with the snapshot, the view and the recovery from a gap. [Evidence](evidence/task-2.2-activity.md). It exists only while agents use exOS. The route stays `direct`, so no installed Macus has it, and nothing has run against a real exOS (2.6).
  - Open: `workloads:{target}` and `workload:{target}:{project}/{name}` with `workloads.read`. exOS has not built these channels yet ([its task 3.2](https://github.com/upmaru/exos/blob/91e7f0c000a3b5566ed22e5a76ca8636f7495862/openspec/changes/add-routed-workload-providers/tasks.md)).
- [ ] 2.3 Container DNS records from exOS channels instead of Incus.
- [x] 2.4 `exos_unavailable` tool errors, and search results that report exOS as unavailable. Verified with fixtures only. [Evidence](evidence/task-2.1-agent-reads.md).
- [ ] 2.5 Run fixtures for every scenario in `exos-relay` “Workload operations through exOS”, “Scopes signed for agents”, “Agreement to changes through exOS”, “Agent access ends with its token”, “Effective agent access shown” and “Live data from exOS Channels” and the stage 1 acceptance scenarios. Count submissions across a lost reply, denial, provider withdrawal and a gateway restart.
- [ ] 2.6 Hardware acceptance on Apple Silicon, isolated state, explicit opt-in:
  - Needs [`add-exos-incus-certificate`](../add-exos-incus-certificate/tasks.md): the restricted client certificate with which `exos-incus` reaches Incus, the projects that it covers, and the listener inside the appliance.
  - discover `incus_instance_create` through MCP. Deny one request. Record the pending execution ID for a separate request and approve its exact plan with `start: true`. Disconnect after native submission. Recover status by target and execution ID and resume progress from the last cursor. Correlate the journal, dispatch and native operation. Verify zero native submissions for denial and one for success.
  - verify the running container in `/live` and workload DNS. Refuse agent exec, stop, delete and writes via direct MCP, native Incus or Docker with no additional mutation.
  - stop exOS. Check `exos_unavailable` for workload execution, local search results with the exOS source unavailable, working host operations and `/runtime`, unavailable workload topics and `SERVFAIL` for feed-dependent names.
  - exercise restart and a broken-release rollback through the host runtime. Verify workload continuity, fresh admission, journal gap, live snapshots and DNS recovery without replay or fallback.
  - after recovery, have the owner stop and delete the test container through the existing gateway port with separate native credentials. Verify attributed `ungoverned_change` events, live removal and DNS withdrawal. Retain a redacted hardware record.
- [ ] 2.7 After 2.6 and 2.14 pass, remove `Macus.Dex.IncusExecutor`, `Macus.Dex.NativeExecutor`, `Macus.MCP.IncusHost` and the `/live` Incus observers.

### Agents connected before and after the switch

Design decision 12. Tasks 2.8 to 2.13 come before the switch, and 2.14 belongs to its acceptance. The numbers continue so that 2.1 to 2.7 keep theirs.

- [ ] 2.8 **Owner decision:** decide the choices in design decision 12: switching only with instance reads, the agent projects, agreeing again to changes, and access after a rollback. Record them there and correct the requirements if a choice differs from the recommendation. Then confirm with exOS every row of “What exOS must provide first”. Verification: strict OpenSpec validation, and a link to the exOS change for each row.
  - Done: the owner accepted all four recommendations on 27 December 2026 by merging upmaru/macus#148. They are recorded in design decision 12. The requirements already say the same.
  - Open: exOS has built or specified every row of “What exOS must provide first”, with links there. The last one was the [body of its route for approvals](https://github.com/upmaru/exos/blob/91e7f0c000a3b5566ed22e5a76ca8636f7495862/openspec/changes/add-governed-incus-providers/design.md#5-prepare-approve-and-submit-one-exact-plan), which it has specified since.
- [x] 2.9 Server: sign the scopes for each route and access. Reserve `macus:owner`. Refuse another `target_id`. Give a submission its own deadline of up to five minutes, separate from the wait of the call. Verification: tests of the exact signed scopes for each row of the table and each kind of token: look only, changes allowed before and after the switch, issued by hand with every scope, without `incus.read`, and with principal `owner`. A fixture with exOS's intake rules refuses each look-only write. [Evidence](evidence/task-2.9-agent-scopes.md). No request used it before 2.1.
- [x] 2.10 Server: count route changes and store the count with each token. Add the agent projects, the owner grants written on agreement, their withdrawal and the outstanding state. Verification: tests of an upgraded store without counts, agreement for one of two agents, refused and unanswered grants, a lost answer to a policy change, removal while exOS is down, and two switches with a rollback between them. No route change adds authority to any token. After a rollback, no token from before it reaches a workload operation through `/mcp`, whether it has no count, is from before the switch or was issued on the exOS route.
  - Done with 2.9, which needs it to tell the tokens apart: the count of route changes, the count stored with each token, and the tests of an upgraded store without counts and of two switches with a rollback between them. The route is a governed record (`add-server-store`), and the count is its lock version. Only the owner's command changes the route (2.21).
  - Everything else is in place with fixtures ([evidence](evidence/task-2.10-agent-grants.md)). No release configures an exOS client yet, and the switch is refused (2.21). The relay of approvals has to ask `Macus.Store.AgentGrants.outstanding?/1` (2.11).
- [ ] 2.11 Server and CLI: show waiting requests to the owner with their plan and remaining time, and relay approval or denial from the control socket as `macus:owner`. Verification: tests of approval, denial, expiry, a server restart while one waits, a second decision, and an attempt through `/mcp` and with every kind of token.
  - An approval waits for the owner's confirmation, tasks 1.3 and 2.3 to 2.6 of [`allow-app-agent-requests`](../allow-app-agent-requests/tasks.md). Showing and denying do not. No approval goes to a request from before the end of an earlier access ([decision 8](../allow-app-agent-requests/design.md#8-which-project-is-meant) there), with a test for each side of that revision. That needs task 1.5 of [`add-agent-repo-projects`](../add-agent-repo-projects/tasks.md). A usable key belongs to the check that replaces `:owner_approvals` in `Macus.ExOS.Switch`.
  - The commands are `macus mcp project requests`, `approve` and `deny`, for containers and projects alike. Their `--json` form for the app is task 3.1 of [`allow-app-agent-requests`](../allow-app-agent-requests/tasks.md).

> **Projects belong to one agent each.** [`add-agent-repo-projects`](../add-agent-repo-projects/design.md) changes what 2.10 and 2.21 built: one set of projects for all agents, named before the switch. Its tasks 1.1 and 1.5 correct that. 2.12, 2.13 and 2.20 follow the corrected requirements.

- [ ] 2.12 CLI: show the effective access in `macus mcp client add` and `list` and in their JSON output. Update `docs/mcp.md` with the switch and not before it. Verification: tests of each state in design decision 12, and that before the switch the text output is byte for byte today's and the JSON output differs only by the two new fields.
  - Done with fixtures: the access in `add` and `list`, both JSON fields, and `macus mcp client projects`, which shows and names the agent projects ([evidence](evidence/task-2.12-access-shown.md)).
  - Done with fixtures: `project_access`, so that only what exOS confirmed is shown as access, for each project, and the access in `add` after the earlier token is revoked (upmaru/macus#174).
  - Open: `docs/mcp.md` and the help text of `projects`, which belong to the switch.
- [ ] 2.13 In `upmaru/opsmaru-desktop`, under its own change: replace the texts listed in design decision 12, read the new JSON output, with `project_access` as the only source of where an agent has access, and add the new states. Pin that revision here. Verification: app tests of each state for both routes, and a switch refused with an earlier pin.
- [ ] 2.14 Hardware acceptance on Apple Silicon, isolated state, explicit opt-in, with the real exOS intake and policy. Connect `look` as look only and `change` with changes allowed **before** the switch. Count the requests that reach exOS intake, native Incus and the old executors in every step. The old executors must receive none between the switch and the rollback, and none at any time after the switch for a token issued before the rollback.
  - **Before the switch.** Both work on the direct path, and the texts are today's. This only sets up the test. It is not the first-run acceptance, which stays in `add-first-run-onboarding` 5.1 with its own record.
  - **Switch.** Without a new setup, `look` sees nothing until the owner adds it to a project. Then it finds and runs the offered reads there and sees no other project. `change` can do the same and nothing more. CLI and Ready show both, and that `change` needs agreement.
  - **Look only.** `look` asks for create, exec, stop, update and delete by name. Zero submissions reach Incus.
  - **Agreement.** Allow changes for `change` again. `look` keeps its access. `change` finds create.
  - **Denial.** `change` asks for a create outside its grant, one that the owner denies and one that expires. Zero native submissions for all three.
  - **Lost answer.** Lose the answer to one create before the agent gets the execution ID, and repeat it with the same key. Approve it once. Verify one execution, one native create and the running instance.
  - **No exec or stop.** `change` tries exec, stop and delete on that instance through `/mcp`, native Incus and Docker. All are refused and the instance keeps running.
  - **Outage.** Stop exOS while one create waits. Both agents get `exos_unavailable`, host operations work and Ready says why. After recovery the create ran at most once, and only if it was approved in time.
  - **Rotation.** Replace the token of `change` with the same access while a create waits, then approve it: one create. Repeat with a replacement without changes: no create. The earlier tokens are refused.
  - **Revocation.** Remove `change` while a create waits, and again while exOS is down. No create, no grant left in `GET /policy` after recovery, and `look` is unaffected.
  - **Journal (2.22).** Upgrade the runtime: the checks continue without a warning (`verified`). Restore older data: Macus warns with `rolled_back`, `look` keeps working, and after the owner accepts the state the warning ends. As the last step of the whole run, after “Rollback”, because it deletes the disks: reset the runtime and start it again. Macus warns with `wrong_key` and pins the new key only after the owner accepts it. Then the warning ends. This step also covers 6.4 of `keep-exos-state-on-data-disk`.
  - **Rollback.** Roll stage 1 back. Neither agent reaches an instance and no waiting request runs. Connect `look` again: it works on the direct path with today's texts. Switch once more: no token gains anything.

  Retain a redacted record, separate from 2.6 and from the first run.
- [x] 2.21 Server and CLI: the owner's command for the switch and for the rollback. It stops admitting agent requests, lets the running ones end or ends them, and only then changes the route (design decision 12). Until then, a request that was admitted before a route change ends on the path where it began. It refuses the switch as the requirements say. 2.6 and 2.14 need it, and use it on isolated state only. Verification: tests of a long command, a waiting create and a new request at the moment of each change, and that no request moves from one path to the other.
  - Done with fixtures ([evidence](evidence/task-2.21-route-switch.md)). The switch is refused on every Macus of today, because the reader key, exOS's instance reads, the owner's approvals, the journal checkpoints, live data from exOS and the app's new texts are not in place.
  - Tasks 2.2, 2.3, 2.5, 2.11, 2.13, 2.17, 2.18 and 2.22 each replace their entry in `Macus.ExOS.Switch` with a check. The help text and `docs/mcp.md` name the command when the switch is offered.

### The reader key and the owner's view

Design decisions 14 to 18. exOS refuses every operation and search without a reader key, so 2.15 to 2.18 come before any run against a real exOS (2.6, 2.14) and before the switch. 2.19 and 2.20 come before 2.11. 2.22 comes after 2.20 and before the switch. Decision 17 has the complete order.

- [x] 2.15 **Owner decision:** the choices marked in design decision 14 (the key in an owner-only file, agents stop when it is lost) and decision 15 (only waiting previews are opened), and where content is opened (`adopt-post-quantum-crypto` decision 6). Correct the requirements if a choice differs from the recommendation. Verification: strict OpenSpec validation.
  - Done: the owner accepted all of these choices as recommended on 28 December 2026 by merging upmaru/macus#162. The requirements already say the same.
- [ ] 2.16 Guest helper, daemon and server: accept the `reader` object, serve the host-only seed port, report the digest and the reader key ID in health, and deliver the seed over the private socket. Remove `/etc/macus-exos-seed.json`. This needs neither the reader key nor OTP 28. Verification: tests of an equal, changed, malformed, oversized and private-value seed, a peer other than CID 2, a write that is interrupted, exactly one restart of exOS for a change, a new root, and that the gateway answers the route as unknown.
  The code and tests are in place ([evidence](evidence/task-2.16-seed-delivery.md)). Open: a run on a real appliance, whose image must first tell exOS to read the installed file, and the names in the seed, which 2.17 settles.
- [ ] 2.17 Server: make, store, check and load the reader key, together with the signing key. Verification: tests of each file check, a stop at each step of the first creation, a store without the file, an appliance that names an unknown key, and a search of logs, errors and answers for key bytes. No request changes its path.
  - Decided by the owner on 30 December 2026: Macus generates the host ID (design decision 14). The target is `local`, the gateway `macus` and the domain `macus.internal`.
  - Done on the server with fixtures ([evidence](evidence/task-2.17-host-id-and-reader-key.md)): the host ID, both keys, the seed with the host in `targets`, and the comparison with the data disk.
  - Done in the guest and the daemon with fixtures ([evidence](evidence/task-2.17-host-id-in-the-appliance.md)): the host ID on the data disk, its report, and the refusal of a seed for another host.
  - Open: a run on a real appliance, whose image keeps the exOS state on the data disk. Until there is one the server makes and sends nothing.
- [ ] 2.18 Server and CLI: replace the key, keep retired ones, report a missing one and stop agent requests to exOS meanwhile. Document the loss and the move to another Mac in `docs/server.md`. Verification: tests of every scenario in `exos-relay` “Reader key replacement”, a stop at each step, content of two retired keys, and zero requests to exOS while the key is missing.
  - Done on the server with fixtures ([evidence](evidence/task-2.17-host-id-and-reader-key.md)): the replacement and the report on the control socket, retired keys, the stop of agent requests, the check in the switch, and `docs/server.md`.
  - Done in the CLI with fixtures ([evidence](evidence/task-2.17-host-id-in-the-appliance.md)): `macus exos reader-key replace`, and the report in `macus runtime status` and `macus doctor`.
  - Open: a run on a real appliance.
- [ ] 2.19 Server: open the preview of a waiting request for the owner. Verification: tests of every scenario in `exos-relay` “Opening sealed content for the owner” with envelopes sealed as exOS does, removed content, a retired and a missing key, and a search of the database, logs, access log, errors and a forced crash for a marker in the preview.
  - Check the largest content that exOS can seal. Macus opens at most 4 MiB, and `ExOS.Crypto.Seal` has no limit of its own.
- [ ] 2.20 Name `macus:owner` as approver and operator reader in the baseline and the owner grants, and sign the scopes of design decision 16. Verification: tests of the exact signed scopes of each row and of a refusal for every bearer credential. A fixture with exOS's visibility rules shows a waiting request, its preview and its end, and shows no end once the operator reader is taken away.
  - Also: `create` in `project_access` is `working` only where both documents name `macus:owner` as an approver, because exOS refuses a create that nobody can approve.
  - [Fixture checks](evidence/task-2.20-owner-roles.md) cover owner grants, effective creates and target scopes. The full visibility sequence, per-agent projects, provisioned baseline and host journal checks remain open.
- [ ] 2.22 Server, CLI and guest helper: keep and check exOS's journal checkpoints, warn the owner, and let the owner accept a restored older state (design decision 18). Pin the public signing key that the helper reports, and name `macus:owner` as operator reader for the host ID. Add the notes that name `macus exos journal accept` to upgrade, rollback and runtime reset, as `keep-exos-state-on-data-disk` describes. Verification: tests of every scenario in `exos-relay` “Journal checkpoints kept by Macus” with chains and signatures made as exOS does, a server that stops between the check and the save, an accept that is not confirmed, the exact signed scopes, a search of the store, logs and answers for a marker in an entry, and tests of the notes in upgrade, rollback and reset, with the scenario “Reset” of `keep-exos-state-on-data-disk`. The check covers the field `namespace` of each entry, with a fixture of upmaru/exos (`record-journal-namespaces`).
  - Decided: the owner accepted the four choices of design decision 18 as recommended on 28 December 2026 by merging upmaru/macus#170. The requirements already say the same.
  - Waits for: the exOS state and its signing key on the data disk, so that a runtime upgrade keeps both, and the key in the health of the guest helper. The change [`keep-exos-state-on-data-disk`](../keep-exos-state-on-data-disk/tasks.md) plans this.
  - Waits for exOS and its image: a reader whom the policy names for the host ID reads the checkpoint and every entry, and the image makes the signing key.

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
