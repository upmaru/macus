# Proposal

## Why

Macus does two jobs today. It is the owner's gateway, handling authentication, TLS, MCP, the runtime API and live data. It is also a workload host. Through `opsmaru_incus` and `opsmaru_containers` it runs Incus operations for agents, proxies native `/1.0`, serves the Docker Engine API from Incus, keeps Incus and Docker client trust, and observes Incus for `/live` and container DNS.

exOS is becoming the governed execution host inside the appliance. Its PRs and changes:

- upmaru/exos#5 `add-governed-incus-providers`: governed Incus operations through a restricted certificate.
- upmaru/exos#9 `add-execution-journal`: an append-only journal of every action and response.
- upmaru/exos#10, gateway-only exOS: no MCP, and only Macus or Opsmaru may control it.
- `add-routed-workload-providers`: the Nix-built `exos-router`, with providers behind it:
  - `exos-incus` and `exos-caddy`, which exOS calls with its own operations;
  - `exos-incus-gateway` for native Incus;
  - `exos-containers-gateway` for the Docker Engine API.

Once exOS serves those surfaces, Macus duplicates them and works around exOS's policy and journal. An agent could change a workload through Macus's own Incus executors and leave nothing in the journal. Docker and native Incus traffic would bypass exOS entirely.

The owner decided on 2026-12-11 that Macus authenticates and exOS executes. Macus must not depend on `opsmaru_incus` or `opsmaru_containers` at all. Every workload request crosses one private transport to exOS, carrying a signed statement of who asked. Control traffic gets stable HTTPS names under `macus.internal`, and web previews share the same loopback port without Macus decrypting them.

## What Changes

**One private transport to exOS.**
- The Swift daemon serves a new owner-only Unix socket, `exos.sock`.
- It relays each connection through the existing flow-controlled relay to guest vsock port 8446. That port admits only the host (CID 2) and connects to `exos-router` at `/run/exos-router/router.sock`.
- Upgrades are byte-copied after the handshake: Incus exec and console WebSockets, and Docker attach and exec hijacks.
- exOS readiness becomes part of runtime health.

**No bypass.**
- Once all three stages land, there is no `incus.sock`, no vsock 8443 Incus bridge and no break-glass path around exOS.
- While exOS is down, `/1.0`, Docker and agent operations fail with `exos_unavailable` in each protocol's own error shape. Workloads keep running.
- Recovery is appliance-level and goes through `/runtime`, which does not depend on exOS: restart, root upgrade, rollback and backups.
- Runtime upgrade still compares the Incus inventory before and after. It reads the names from a read-only endpoint on the guest helper instead of an Incus bridge.

**Signed request assertions.**
- Macus authenticates each caller and signs each forwarded request under [`gateway-assertions`](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md).
- The public key goes into the appliance seed.
- Macus also makes the reader key to which exOS seals its journal, keeps the private half on the Mac, and delivers both public keys to the running appliance. It opens only the preview of a request that waits for the owner (design decisions 14 and 15).
- Macus keeps the last signed checkpoint of the exOS journal that it verified, and warns the owner when the journal does not continue it (design decision 18).
- For the native Incus and Docker names, the assertion also carries the TLS client certificate's fingerprint. exOS then decides trust and enrollment, and Macus keeps no Incus or Docker trust store.
- Large bodies stream without buffering. Macus hashes them as they pass and ends them with the signed end record defined by `gateway-assertions`. exOS and its providers commit only on a match.

**Names and certificates.**
- One loopback listener on `:443` routes connections by SNI.
- Macus terminates TLS for the control names:
  - `macus.internal`: the gateway (`/mcp`, `/runtime`, `/live`);
  - `incus.macus.internal`: native Incus;
  - `docker.macus.internal`: the Docker API over TLS.
- exOS has no hostname.
- Preview names that exOS registered through `exos-caddy` leases are passed to the ingress Caddy undecrypted, over `exos.sock`.
- Name precedence: reserved labels, then registered previews, then automatic instance names. A shadowed instance stays reachable at `<instance>.default.macus.internal`.
- One Macus root CA, whose private key stays on the Mac. The exOS ingress gets a name-constrained intermediate CA.

**exOS drives the rest of Macus.**
- MCP `search` merges Macus host operations with exOS `POST /catalog/search`. `execute` forwards exOS operations to `POST /executions`.
- `/live` relays exOS Channels for workloads, a single workload and activity.
- Port forwarding and container DNS records follow exOS events. Macus provisions the shared-folder path table to exOS.

**Staged switchover.** Each stage keeps today's path until it passes explicit hardware acceptance on isolated state:
1. Agent operations, live data and workload DNS use exOS. The first governed Incus operation creates a container with optional start. Agents lose direct Incus operations at cutover. Command execution needs governed instance access, and agent stop and delete need separate provider contracts. The owner cleans up the test container through the existing native gateway after recovery. An agent connected before the switch can at most look until the owner agrees to changes again, and the owner approves each change (design decision 12).
2. Docker goes through `exos-containers-gateway`.
3. `/1.0` goes through `exos-incus-gateway`. Then both libraries, the Incus coverage tooling, `incus.sock` and the 8443 bridge are removed.

**What is removed.** At the end:
- `Macus.Proxy` and its trust and enrollment;
- `Macus.Docker`, except published-port forwarding and the docker context;
- the dex Incus and native executors;
- `Macus.MCP.IncusHost`;
- the Incus observers behind `/live`;
- `Macus.Incus.Coverage`, `Macus.Incus.Evidence` and their Mix tasks;
- the `opsmaru_incus` and `opsmaru_containers` dependencies.

**What stays.**
- Owner and agent authentication, and bearer credentials.
- MCP through `tama_mcp`, with `tama_dex` indexing only Macus host operations.
- Macus host operations and `/runtime`.
- The VM and its launchd jobs.
- The docker context on the Mac's Unix socket.
- Published-port forwarding through the existing guest loopback relay (vsock 8445).
- The container DNS name server and its helper.
- Shares.

## Capabilities

### New Capabilities

- `exos-relay`:
  - the private exOS transport and readiness;
  - outage behaviour with no bypass;
  - assertions, certificate trust delegation and streamed-body digests;
  - workload operations, live data and host integration driven by exOS;
  - removal of the workload libraries and the staged switchover;
  - the upgrade inventory without an Incus bridge.
- `gateway-names`:
  - the `:443` SNI listener, control names and preview passthrough;
  - name precedence and shadowing;
  - the single root CA and its constrained intermediate;
  - client trust setup;
  - fallback without the resolver.

### Modified Capabilities

- `incus-transport`:
  - "Local endpoints": `exos.sock` replaces `incus.sock`.
  - "Transparent proxy" and "Relay availability": the relay ends at `exos-router`.
  - "Host-only helper": the guest ports are now the exOS relay, health and the read-only inventory.
  - "Shared client bridge reuse" (added by `add-elixir-server`) is removed.
- `incus-client` (added by `add-elixir-server`): removed. Macus no longer embeds an Incus client.

## Impact

- **Swift:**
  - `exos.sock` and the relay to vsock 8446;
  - exOS readiness in health and status;
  - removal of `incus.sock`, its relay and `RelayIncusQuery`;
  - the inventory read from the guest helper;
  - `macus client setup` and `macus doctor` for names, CA trust and shadowing;
  - the effective access of agents in `macus mcp client`, and the owner's approvals.
- **Server:**
  - an `exos.sock` client with the assertion signer and the signed end record for streamed bodies;
  - the SNI listener, the CA and leaf certificates;
  - relays for `/1.0`, Docker, `/live` and previews;
  - MCP forwarding, with fixed scopes for agents and the owner grants behind them;
  - event consumers for port forwarding, DNS and preview names;
  - removal of the modules and dependencies listed above.
- **Appliance (`macus-appliance` and exOS):**
  - the guest helper listens on vsock 8446 for `exos-router`, and later drops 8443;
  - the read-only inventory endpoint;
  - a host-only port that takes the seed with the gateway's public keys while the appliance runs.

  The exOS side is specified in `add-routed-workload-providers`.
- **Other changes:**
  - `add-container-dns` takes its records from exOS and adopts the name precedence and the default-project alias.
  - `add-local-ingress`, on the unmerged branch `feature/local-https-ingress`, should route through the `:443` SNI split, use the Macus intermediate CA instead of Caddy's own CA, and write routes only through `exos-caddy`. This change does not edit it; tasks record the coordination.
- **AGENTS.md** stays true: the gateway's public routes are still `/runtime`, native `/1.0`, `/mcp` and `/live`. Names add hosts, not routes. Macus implements no workload operations, and Incus remains canonical behind exOS.
- **Project context:** `openspec/config.yaml` says Macus depends on `opsmaru_incus`. Stage 3 updates that sentence.
