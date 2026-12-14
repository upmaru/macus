# Design

## Context

**The network today.** The VM has one virtio NIC on `VZNATNetworkDeviceAttachment` (`Sources/Macus/Virtualization/VirtualMachineConfiguration.swift`). macOS puts it on vmnet's shared network, by default `192.168.64.0/24` on a `bridge100` interface that exists only while a VM runs. The guest gets its `eth0` address by DHCP from macOS. Incus runs a managed bridge `incusbr0` with `ipv4.address: auto`, `ipv4.nat: true` and no IPv6 (`Integration/guest/bootstrap.sh` preseed), so its subnet is a random `10.x.y.0/24` chosen at first boot. The Mac can reach the VM's `192.168.64.x` address but has no route to `10.x.y.0/24`.

**Forwarding inside the VM already works.** The exOS appliance sets `net.ipv4.ip_forward = 1`, enables nftables for Incus and disables the NixOS firewall (`upmaru/macus-appliance` `nix/appliance.nix`). The Alpine bootstrap sets `net.ipv4.ip_forward=1`. Incus's own nftables rules masquerade only connections that leave the bridge. A connection the Mac opens to a container is not rewritten, and conntrack carries its replies back the same way.

**Where workloads live.**

| Workload | Incus project | Address on `incusbr0` | Identity |
| --- | --- | --- | --- |
| Incus instance | `default` or any user project | its own | instance name |
| Native Docker container | `macus-containers` | its own | instance `oc-<12 hex>`, Docker name in its config (`Opsmaru.Containers.Native.Container.name_key/0`) |
| Nested Docker container | inside instance `engine` of `macus-docker` | none; it is on a Docker network inside the engine | Docker name and Compose labels, from dockerd |

**What Incus DNS gives today.** Each managed bridge runs dnsmasq for DHCP and DNS on the bridge address under `dns.domain` (default `incus`). Records come from DHCP leases. An instance in a non-default project is registered as `<instance>.<domain>`, the project dropped, so two projects can collide ([forum, Incus 6.0.2](https://discuss.linuxcontainers.org/t/project-name-being-used-as-domain-name-in-dhcp/21699)). OCI containers got leases only from Incus 6.5, and lost their names when leases expired until DHCP renewal landed ([lxc/incus#1106](https://github.com/lxc/incus/issues/1106)). A native Docker container would appear as `oc-<id>`, not by its Docker name. Nested Docker containers do not appear at all. Incus's built-in DNS server for network zones answers only zone transfers (AXFR), so it needs another authoritative server in front of it ([network zones](https://linuxcontainers.org/incus/docs/main/howto/network_zones/)).

**What macOS offers.** A file `/etc/resolver/<domain>` sends every lookup under that domain through the system resolver to the named server and port (resolver(5)). This is how puma-dev and similar tools serve `.test`. Writing it needs root. Routes need root too, and a route through a `bridge100` next hop disappears with the interface when the VM stops.

## Goals and non-goals

**Goals:** stable names for every Incus instance and Docker container that the Mac can resolve, the Mac reaching those workloads directly, one API for enable, disable and status, no root for the base install, and truthful status when any piece is missing.

**Non-goals:** forwarding published ports to `localhost` (the published-ports change), HTTPS and hostnames from labels (`add-local-ingress`), names on the LAN or for other machines, IPv6 (the bridge has none), and changing any Incus network configuration.

## Decisions

### 1. The domain is `macus.internal`

ICANN reserved `.internal` for private use on 2024-07-29 and will never delegate it, so it cannot collide with a public name. `.local` belongs to multicast DNS: macOS sends it to mDNSResponder, and unicast answers for it are slow or ignored depending on the tool. `.test` is reserved for testing, and `.home.arpa` for home networks.

The domain is a runtime setting with `macus.internal` as the default. A chosen domain must be a valid lowercase name of at most 4 labels, must not end in `.local`, and must not already have a resolver file that Macus did not write.

### 2. The Macus server answers, not the bridge's dnsmasq

The Elixir server runs the name server, and it reads its records through the Incus and Docker APIs it already uses.

- **Why:** dnsmasq knows only DHCP names, so it cannot answer Docker names, Compose services or project-qualified names without Macus writing records into the guest. Feeding it would mean either a new guest-helper write path for a `hostsdir`, or `raw.dnsmasq` updates that restart dnsmasq on every container change. The Incus API already has every instance's addresses in every project, and the server already reads Docker state. A server on `127.0.0.1` also keeps resolving while the bridge route is missing, so status can tell "name unknown" from "address unreachable".
- **Where Incus DNS still applies:** containers inside the VM keep resolving each other through dnsmasq as `<instance>.incus`. Macus does not change `dns.domain`, so it does not touch the user's bridge configuration.
- **Rejected: point `/etc/resolver` at the bridge's dnsmasq.** It is the smallest change, and it gives the same name inside and outside the VM. It cannot serve Docker names, its project names collide, its OCI names depend on the Incus version's lease renewal, and every lookup fails when the route is missing.
- **Rejected: Incus network zones with an AXFR secondary in exOS.** Zones give project-aware records and custom records through the Incus API. They need a second DNS server in the appliance, a guest image change and zone configuration on every network, and they still have no Docker names.
- **Implementation:** one supervised `Macus.DNS` subtree in the server, with a UDP listener and a TCP listener on `127.0.0.1` and the configured port (default `53053`). It encodes and decodes messages with OTP's `inet_dns`, as OTP's own resolver does, and fuzz tests the decoder. It answers `A` queries, answers `AAAA` with no data for names that exist, answers `SOA` for the zone apex, and refuses names outside the domain. Answers carry a TTL of 5 seconds and negative answers a 5-second SOA minimum, so a container that moves or stops is not cached for long.

### 3. Name rules

Names are matched without regard to case. Each label must be a valid DNS label of at most 63 characters, or the workload is skipped and reported.

| Name | Answers |
| --- | --- |
| `<instance>.macus.internal` | every IPv4 address of the instance's NICs on a managed bridge, default project |
| `<instance>.<project>.macus.internal` | the same, for any other project |
| `<container>.docker.macus.internal` | a native container's own address, or a nested container's engine instance address |
| `<service>.<compose project>.docker.macus.internal` | every running replica's address, by the same rule |

- The projects `macus-docker` and `macus-containers` are Macus's own. Their instances are named only through `docker.macus.internal`.
- An Incus project named `docker` would be hidden by the Docker names, so its instances are skipped and status reports it.
- A default-project instance named `docker` still answers `docker.macus.internal`. Only names below it belong to Docker. Decision 10 explains when the control label takes precedence.
- A nested container's own address is on a Docker network inside the engine, which the Mac cannot reach. Its name resolves to the engine instance, so its published ports work by name. Native containers need no published ports, because every port on their own address is reachable.
- A name that matches more than one workload, such as two Docker containers whose names differ only in case, answers nothing, and status lists the conflict. It never answers one of them at random.

### 4. Records follow Incus events and the Docker engines

The cache is built from `GET /1.0/instances?all-projects=true&recursion=2` and kept current from the Incus lifecycle event stream, with a full resync every 30 seconds. DHCP assigns an address shortly after start, so a query for a running instance with no address yet triggers one bounded state read (500 ms) before the answer. Nested containers come from dockerd's container list and event stream through the existing Docker dialer. When the engine is unreachable, Docker names answer `SERVFAIL`, so clients retry instead of caching a negative answer. When Incus is unreachable, every workload name answers `SERVFAIL`. Decision 10 covers the switch to exOS feeds.

### 5. The Mac reaches the bridge through a route

After the VM is ready, the Swift runtime reads the VM's `eth0` IPv4 address from Incus (`GET /1.0/networks/eth0/state`) and every managed bridge's IPv4 subnet (`GET /1.0/networks?recursion=1`). It asks the helper to route each subnet through the VM address. A container's real address then works from the Mac for TCP, UDP and ICMP on every port, as it does inside the VM.

- **Why:** it is what developers expect from OrbStack and from Linux hosts, it needs no per-port configuration, and it makes nested published ports reachable by name before the `localhost` forwarder exists.
- **Rejected: proxy through the VM.** Names would resolve to the VM's address and the VM would forward chosen ports. Two containers could not both serve port 80, every port would need configuration, and UDP and ICMP would not work. It also duplicates the published-ports forwarder.
- **Conflicts:** a bridge subnet that overlaps an interface network or a route with a prefix length of 8 or more on the Mac (a LAN, a VPN's split routes, another VM tool) is not routed. Routes shorter than `/8` are not conflicts: the default route and the `0.0.0.0/1` plus `128.0.0.0/1` pair of full-tunnel VPNs cover every address, and the bridge route is more specific, so it wins without hiding anything they serve except the bridge subnet itself. Status reports `route_conflict` with the overlapping route. Names still resolve. Macus does not renumber the bridge: Incus already provides that (`incus network set incusbr0 ipv4.address=…`), and the next start routes the new subnet.
- **Lifetime:** macOS removes the route when the VM stops. The runtime asks for it again after every start and after a bridge subnet changes, which the Incus event stream reports.

### 6. A privileged helper with one job

Writing `/etc/resolver/<domain>` and adding routes need root. The base install stays root-free: the `service-delivery` rule that Macus installs and runs per user without root still holds, and none of this runs unless the owner installs the helper.

- **Install:** `sudo macus network helper install` copies `libexec/macus/macus-network-helper` to `/Library/PrivilegedHelperTools/com.upmaru.macus.network-helper`, owned by `root:wheel` with mode `0755`, after checking its SHA-256 against the package's `macus-build.json`. It writes `/Library/LaunchDaemons/com.upmaru.macus.network-helper.plist`, which starts the helper on demand from a launchd socket at `/var/run/com.upmaru.macus.network-helper.sock`, and records the installing user's UID in `/Library/Application Support/Macus/network-helper.json`. The daemon never runs a binary under the Homebrew prefix, because the user owns that path and could replace it.
- **Who may call it:** the socket accepts connections, and the helper checks the peer's UID with `getpeereid` against the recorded owner. Anyone else is refused.
- **What it accepts:** one versioned desired-state message, `{"version": 1, "resolver": {"domain", "port"} | null, "routes": [{"destination", "gateway"}]}`. It replies with the applied state and a reason for each part it refused.
- **What it checks:**
  - The resolver file always names `127.0.0.1`. The domain follows decision 1. The helper writes only files whose first line is its marker, and refuses a file that exists without it.
  - A route destination must be inside `10.0.0.0/8`, `172.16.0.0/12` or `192.168.0.0/16`, with a prefix of `/16` or longer. It must not overlap the vmnet shared network, any interface network, or any route the helper does not own with a prefix length of 8 or more (decision 5).
  - The gateway must be on-link through a bridge interface whose address is in the vmnet shared network, read from `/Library/Preferences/SystemConfiguration/com.apple.vmnet.plist` (default `192.168.64.0/24`).
- **How it acts:** it calls the routing socket and writes files directly, never through a shell, and keeps a record of what it installed so that it removes only its own routes and files. A `null` resolver and an empty route list remove everything it installed.
- **Versioning:** the runtime checks the helper's protocol version. A helper older than the package reports `helper_outdated` with the reinstall command. Ordinary upgrades that keep protocol 1 need no reinstall.
- **Uninstall:** `sudo macus network helper uninstall` removes the resolver file, the routes, the LaunchDaemon, the binary and its record. Uninstalling Macus with Homebrew does not, because Homebrew does not run as root, so the docs and `brew` caveats name the command.
- **Rejected: run `sudo` at every start.** A launchd job, the MCP server and an app button cannot answer a password prompt, and the route has to come back after every start.
- **Rejected: an `SMAppService` daemon.** It needs an app bundle, and Macus installs as a command-line tool without a GUI. The native app can adopt it later behind the same protocol.

### 7. One API, three callers

The setting lives in the runtime configuration as `network.dns = {enabled, domain, port}`, default off.

- `GET /runtime/network` returns `dns.enabled`, `domain`, `port`, an overall `state` and its parts: `server` (`listening`, `port_in_use`, `stopped`), `helper` (`missing`, `outdated`, `ready`), `resolver` (`installed`, `missing`, `foreign_file`) and a `routes` list (`installed`, `route_conflict`, `waiting_for_vm`), with the conflicts and skipped names from decision 3.
- `PUT /runtime/network/dns` with `{enabled, domain?, port?}` is a serialized runtime mutation. It persists the setting, applies it at once if the VM is ready, and otherwise applies it at the next start. It returns the same document as `GET`.
- `state` is `off`, `ready`, `needs_helper`, `degraded` (some part is missing or in conflict) or `waiting_for_vm`.

The callers:

- **CLI:** `macus network dns enable [--domain D] [--port P]`, `macus network dns disable`, `macus network status`, and `sudo macus network helper install|uninstall`. `enable` prints the exact helper command when the state is `needs_helper`.
- **MCP:** the runtime document gains `macus_network_status` (`runtime.read`), `macus_network_dns_enable` and `macus_network_dns_disable` (`runtime.write`), run by `Macus.Dex.RuntimeExecutor` over the same private route. An agent that gets `needs_helper` tells the user the command. It cannot install the helper itself.
- **UI:** the native app's button calls `PUT /runtime/network/dns` with the owner's bearer credential, like its other runtime controls. Installing the helper from the app (with an administrator prompt) belongs to the native-app change.

This answers Zack's question of 2026-12-05: neither an agent-run Caddy setup nor a separate orchestration. The button and the agent flip the same setting, and Macus does the work.

### 8. Lifecycle

- **Enable:** persist the setting. The server starts its listener. If the helper is ready, the runtime sends the resolver and the routes; otherwise the state is `needs_helper`.
- **Start:** after the VM is ready and Incus answers, the runtime sends the desired state, then reports status. A helper failure never fails `macus start`. It degrades DNS and status says why.
- **Stop:** the routes vanish with the VM. The resolver file stays, and lookups answer `SERVFAIL` quickly instead of timing out.
- **Disable:** the runtime sends `resolver: null, routes: []`, and the server stops its listener.
- **Delete runtime:** the same as disable.

### 9. Relation to published ports

The published-ports change forwards a container's published port to `localhost` on the Mac through a forwarder in the Swift runtime over vsock. That needs no root and works without this change. Once the bridge route exists, the forwarder may connect to the container's bridge address directly instead of through vsock. Both changes read the same Docker port bindings, so that inventory belongs in one server module that both use.

### 10. DNS during the exOS routing migration

[`route-workloads-through-exos`](../route-workloads-through-exos/design.md) changes decisions 3 and 4 in stages. Its tasks 1.6, 2.3 and 5.2 own implementation. Keep the old data path available until the corresponding hardware acceptance passes.

- **Foundation.** Reserve the apex, control labels and their subtrees against previews. Protect `default.<domain>` and its subtree for automatic aliases. Every default-project instance gets `<instance>.default.<domain>` so it remains reachable if a control or preview takes its short name. Automatic Docker names under `docker.<domain>` still work.
- **Stage 1.** Switch the workload cache to `workloads:{target}` and container events. Repair gaps from the cursor or a full snapshot. Apply the existing `SERVFAIL` rule to the affected feed.
- **Control names.** Activate loopback answers with the matching listener. The apex comes first in stage 1, followed by `docker` in stage 2 and `incus` in stage 3. Reserving a label prevents a preview from claiming it before that endpoint is ready.
- **Previews.** After ingress reconciliation, follow live `exos-caddy` leases. An eligible preview takes precedence over an automatic name. When the lease ends, recompute the answer so any shadowed workload becomes visible again.

## Follow-up: local ingress

`add-local-ingress` adds HTTPS and hostnames from labels (for example `app.macus.internal` from a `macus.http.host` label) through Caddy, off by default. It needs a decision this change does not make:

- **exOS NixOS module** (the direction agreed on 2026-12-05): a `services.exos.ingress` module in exOS, baked into the appliance but not started, which Macus starts through the guest bridge and configures through Caddy's admin API. The appliance image grows, and Caddy upgrades with the image.
- **Macus-managed Incus OCI instance:** a pinned Caddy image in a `macus-system` project, created and configured by the server through the Incus API like the Docker engine. It needs no guest change and upgrades on its own pin.

The earlier wildcard DNS proposal is superseded by the per-name leases in decision 10. See `route-workloads-through-exos` for the trust and ingress requirements.

## Risks and trade-offs

- **[Tools that skip the system resolver]** → `dig`, `nslookup` and `host` read `/etc/resolv.conf` and ignore `/etc/resolver`, as do some programs with their own resolver. The docs say to test with `dscacheutil -q host -a name web.macus.internal` or `curl`.
- **[VPN clients]** → a full-tunnel VPN can replace routes or resolver order. Status reports a missing route or a lookup that does not reach the server.
- **[Root helper]** → a root daemon is new attack surface. It takes one message type from one UID, accepts only private destinations through the VM's vmnet gateway, writes one kind of file, and never runs a shell or a user-writable binary.
- **[`inet_dns` is internal OTP]** → its API is not documented, but OTP's resolver depends on it. The server pins OTP and tests the codec against fixtures and fuzzed input.
- **[Stale answers]** → a 5-second TTL and the event stream bound staleness. A name for a stopped workload answers no data within one resync.
- **[Incus forwarding rules change]** → hardware acceptance checks that a Mac-initiated connection reaches a container on both appliance bases and both Incus channels.

## Migration

The setting defaults to off, so nothing changes for existing runtimes. Enabling it needs the helper install once. Disabling or uninstalling the helper removes every file and route it made. Downgrading Macus leaves the helper in place but unused. `sudo macus network helper uninstall` from any version with protocol 1 removes it.

## Open questions

- Should a fresh `macus start --dns` enable this in one step, as `--docker` does for Docker setup?
- Should the bridge's `dns.domain` also become `macus.internal`, so containers inside the VM use the same names? It changes the user's bridge, so this change leaves it alone.
- Is port `53053` free on Zack's machines, or should Macus pick a free port at enable and record it?
