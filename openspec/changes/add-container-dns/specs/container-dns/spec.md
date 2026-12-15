# Spec Delta

## ADDED Requirements

### Requirement: Workload domain

Container DNS SHALL serve workload names under one domain, `macus.internal` by default. A configured domain SHALL be a valid lowercase DNS name of at most 4 labels, MUST NOT end in `.local`, and MUST NOT be a domain whose resolver file on the Mac was not written by Macus.

#### Scenario: Default domain

- **WHEN** container DNS is enabled without a domain
- **THEN** workloads resolve under `macus.internal`

#### Scenario: Multicast domain refused

- **WHEN** container DNS is enabled with the domain `macus.local`
- **THEN** the request fails naming the multicast DNS conflict and the setting is unchanged

#### Scenario: Foreign resolver file

- **WHEN** `/etc/resolver/<domain>` exists without the Macus marker
- **THEN** the resolver part reports `foreign_file` and the file is not changed

### Requirement: Workload names

The name server SHALL answer `<instance>.<domain>` for an Incus instance in the default project, `<instance>.<project>.<domain>` for an instance in any other project, `<container>.docker.<domain>` for a Docker container in either engine, and `<service>.<compose project>.docker.<domain>` for a Compose service. Instance names SHALL answer every IPv4 address of the instance on a managed bridge. A native Docker container SHALL answer its own address, and a nested Docker container SHALL answer its engine instance's address. Instances of the projects `macus-docker` and `macus-containers` SHALL be named only under `docker.<domain>`. Names SHALL match without regard to case. A workload whose name is not a valid DNS label, an instance in an Incus project named `docker`, and a name that matches more than one workload SHALL get no answer and SHALL be listed in status.

#### Scenario: Instance in another project

- **WHEN** instance `db` runs in project `work`
- **THEN** `db.work.macus.internal` answers its bridge address and `db.macus.internal` answers nothing unless the default project has its own `db`

#### Scenario: Native Docker container

- **WHEN** `docker run --name api` creates a native container whose instance is `oc-1a2b3c4d5e6f`
- **THEN** `api.docker.macus.internal` answers that instance's bridge address

#### Scenario: Nested Compose service

- **WHEN** Compose project `shop` runs service `web` in the nested engine with port 8080 published
- **THEN** `web.shop.docker.macus.internal` answers the engine instance's bridge address and port 8080 on that name reaches the service from the Mac

#### Scenario: Ambiguous name

- **WHEN** two workloads map to the same name
- **THEN** the name gets no answer and status lists both workloads

### Requirement: Local name server

When container DNS is enabled the Macus server SHALL answer DNS over UDP and TCP on `127.0.0.1` at the configured port, default `53053`, and MUST NOT listen on any other address. It SHALL answer `A` queries for workload names, answer `AAAA` with no data for names that exist, answer `SOA` for the domain apex, and refuse names outside the domain. Answers SHALL carry a TTL of 5 seconds and negative answers a 5-second SOA minimum. Records SHALL come from Incus instance state across all projects and from the Docker engines, kept current from their event streams with a full resync at least every 30 seconds. When Incus or a Docker engine cannot be reached, names that depend on it SHALL answer `SERVFAIL`. The name server MUST NOT write to the guest or change Incus network configuration, and its failures MUST NOT make Incus, runtime, Docker or MCP routes unavailable.

#### Scenario: Loopback only

- **WHEN** container DNS is enabled
- **THEN** the name server accepts queries on `127.0.0.1` and no other address

#### Scenario: Name outside the domain

- **WHEN** the name server receives a query for `example.com`
- **THEN** it answers `REFUSED`

#### Scenario: Address assigned after start

- **WHEN** a query arrives for a running instance whose address is not yet in the cache
- **THEN** the server reads that instance's state once within a bounded wait before it answers

#### Scenario: Engine unreachable

- **WHEN** the nested engine cannot be reached
- **THEN** Docker names in that engine answer `SERVFAIL` and Incus instance names still answer

### Requirement: Staged exOS names and loopback answers

The following rules apply as `route-workloads-through-exos` enables each surface. Until the corresponding switch, the existing sources and answers above apply.

- In stage 1 the server SHALL derive workload records from the exOS `workloads:{target}` channel and container events. It SHALL repair missed events from a cursor or a full snapshot. Names dependent on an unreachable feed SHALL answer `SERVFAIL`.
- Reserved names SHALL take precedence over live previews, then automatic workload names. Macus SHALL refuse and report preview leases for the apex, each control label and its subtree, further reserved labels and their subtrees, and `default.<domain>` and its subtree. Refusal SHALL leave legitimate control and automatic answers intact.
- Each eligible default-project instance SHALL also answer at `<instance>.default.<domain>`. Status and `macus doctor` SHALL list each shadowed name and what shadows it.
- With the resolver enabled, the server SHALL answer control names with `127.0.0.1` as their endpoints activate. The apex activates in stage 1, `docker.<domain>` in stage 2 and `incus.<domain>` in stage 3.
- Once previews are enabled, the server SHALL follow `exos-caddy` lease events on the exOS activity feed. It SHALL answer eligible live previews with `127.0.0.1` and remove the preview answer within one resync after expiry or withdrawal, restoring any eligible automatic answer.

#### Scenario: Default-project alias keeps a shadowed instance

- **WHEN** a preview lease holds `web.macus.internal` and the default project runs instance `web`
- **THEN** `web.macus.internal` answers `127.0.0.1` for the preview and `web.default.macus.internal` answers the instance's bridge address

#### Scenario: Instance named incus

- **WHEN** the default project runs an instance named `incus` and all three control endpoints are active
- **THEN** `incus.macus.internal` answers `127.0.0.1`, the instance answers at `incus.default.macus.internal`, and status and doctor report the shadowing

#### Scenario: A lease cannot replace the fallback alias

- **WHEN** a preview shadows `web.macus.internal` and another lease names `web.default.macus.internal`
- **THEN** Macus refuses that second lease and the alias still answers the bridge address
- **AND** within one resync after the first lease expires the short name again answers the running instance’s bridge address

#### Scenario: Control names answer loopback

- **WHEN** the staged control-name answers are live
- **THEN** `macus.internal`, `incus.macus.internal` and `docker.macus.internal` each answer `127.0.0.1`

#### Scenario: Preview name answered while leased

- **WHEN** exOS reports a live lease for `shop.macus.internal`
- **THEN** that name answers `127.0.0.1`, and within one resync of the lease being withdrawn the preview answer is removed

#### Scenario: Preview under a reserved label

- **WHEN** exOS reports a preview lease for `api.docker.macus.internal`
- **THEN** Macus ignores the preview, preserves any automatic Docker answer and lists the refused name in status

#### Scenario: Feed unavailable after the switchover

- **WHEN** the exOS feed has replaced the engines and cannot be reached
- **THEN** workload names that depend on it answer `SERVFAIL`, and the answers resume from a resync when the feed returns

### Requirement: macOS resolver file

When container DNS is enabled and the helper is ready, `/etc/resolver/<domain>` SHALL name `127.0.0.1` and the configured port, and its first line SHALL be the Macus marker. Disabling container DNS SHALL remove it. Stopping the VM SHALL NOT remove it.

#### Scenario: Lookup through the system resolver

- **WHEN** a Mac program resolves `web.macus.internal` through the system resolver while instance `web` runs
- **THEN** it gets the instance's bridge address

#### Scenario: VM stopped

- **WHEN** the VM is stopped and a workload name is looked up
- **THEN** the name server answers `SERVFAIL` promptly instead of the lookup timing out

### Requirement: Bridge routes

After each VM start, and after a managed bridge's IPv4 subnet changes, the runtime SHALL ask the helper to route every managed bridge's IPv4 subnet through the VM's `eth0` address as Incus reports it. A subnet that overlaps a conflicting Mac route, an interface network, or the vmnet shared network SHALL NOT be routed, and status SHALL report `route_conflict` with the overlap. A conflicting route is one the helper did not install whose prefix length is 8 or more. A default route (`0.0.0.0/0`) and the `0.0.0.0/1` and `128.0.0.0/1` pair that full-tunnel VPNs install SHALL NOT count as conflicts, because the more specific bridge route takes precedence over them. Macus MUST NOT change Incus network configuration to resolve a conflict.

#### Scenario: Direct reachability

- **WHEN** container DNS is ready and a container listens on TCP port 5432
- **THEN** a Mac client connects to the container's bridge address on port 5432 and the container sees the connection come from the Mac's vmnet address

#### Scenario: Ordinary default route

- **WHEN** the Mac has a default route through its Wi-Fi router and no other route overlaps the bridge subnet
- **THEN** the bridge route is installed beside the default route and containers are reachable

#### Scenario: Subnet conflict

- **WHEN** the bridge subnet overlaps a VPN route on the Mac
- **THEN** no route is installed for it, names still resolve, and status reports `route_conflict` naming the VPN route

#### Scenario: VM restart

- **WHEN** the VM stops and starts again
- **THEN** the routes are installed again after the start without user action

### Requirement: Privileged network helper

Root-only changes SHALL be made only by an optional helper that the owner installs explicitly with `sudo macus network helper install`. Installing Macus, `macus start` and enabling container DNS MUST NOT require root. The install SHALL copy the packaged helper to `/Library/PrivilegedHelperTools` owned by `root:wheel` after verifying its SHA-256 against the package build record, and the LaunchDaemon MUST NOT run a binary from a user-writable path. The helper SHALL accept requests only from the UID that installed it, only as one versioned desired-state message, and SHALL refuse a resolver file other than `127.0.0.1` for a valid domain, a route destination outside `10.0.0.0/8`, `172.16.0.0/12` and `192.168.0.0/16` or with a prefix length under 16, a destination that overlaps an interface network, the vmnet shared network or a conflicting route as defined under Bridge routes, and a gateway that is not on-link through the vmnet shared network. It MUST NOT run a shell, and SHALL remove only routes and files it recorded installing. `sudo macus network helper uninstall` SHALL remove the helper, its LaunchDaemon, its record and everything it installed.

#### Scenario: Another user

- **WHEN** a process running as a different UID connects to the helper socket
- **THEN** the request is refused and nothing changes

#### Scenario: Public destination

- **WHEN** the helper is asked to route `8.8.8.0/24`
- **THEN** that route is refused and reported, and the rest of the request is applied

#### Scenario: Tampered helper binary

- **WHEN** the packaged helper's SHA-256 differs from the package build record
- **THEN** install fails and nothing is written under `/Library`

#### Scenario: Uninstall

- **WHEN** the owner runs `sudo macus network helper uninstall`
- **THEN** the resolver file, routes, LaunchDaemon, binary and record are gone

### Requirement: Network API and callers

The private runtime API SHALL provide `GET /runtime/network` and `PUT /runtime/network/dns`. The setting SHALL persist in the runtime configuration, default off. `PUT` SHALL be a serialized runtime mutation that applies the setting at once when the VM is ready and otherwise at the next start, and SHALL return the same document as `GET`. Status SHALL report an overall state of `off`, `ready`, `needs_helper`, `degraded` or `waiting_for_vm`, and the state of the name server, helper, resolver file and each route, with conflicts and skipped names. The CLI commands `macus network dns enable|disable` and `macus network status`, the MCP runtime operations `macus_network_status` (`runtime.read`), `macus_network_dns_enable` and `macus_network_dns_disable` (`runtime.write`), and the native app SHALL use this API and no other path. Enabling without a ready helper SHALL persist the setting and return `needs_helper` with the exact install command. A helper failure MUST NOT fail `macus start`. `macus doctor` SHALL report the same states.

#### Scenario: Agent enables DNS without the helper

- **WHEN** an MCP client runs `macus_network_dns_enable` and the helper is not installed
- **THEN** the setting is saved, the result's state is `needs_helper`, and it names `sudo macus network helper install`

#### Scenario: Button and agent agree

- **WHEN** the native app disables container DNS after an agent enabled it
- **THEN** `macus_network_status` reports `off` and the resolver file and routes are removed

#### Scenario: Enable while stopped

- **WHEN** container DNS is enabled while the VM is stopped
- **THEN** the state is `waiting_for_vm` and the next start installs the routes

#### Scenario: Helper fails during start

- **WHEN** the helper cannot be reached during `macus start`
- **THEN** the start succeeds, the state is `degraded`, and status names the helper

### Requirement: Container DNS acceptance

Unit and protocol tests SHALL cover the name rules, codec fixtures and fuzzed input, the helper's validation with a fake routing table, and the API states. These do not establish acceptance. Hardware acceptance on Apple Silicon with isolated state SHALL, on both the Alpine and exOS appliances, resolve an instance, an instance in another project, a native Docker container and a nested Compose service through the system resolver, connect from the Mac to a native container and to a nested published port by name, restore routes after a VM restart, report a forced subnet conflict, and leave nothing behind after disable and uninstall.

#### Scenario: Acceptance boundary

- **WHEN** only unit and protocol tests pass
- **THEN** container DNS is not reported as hardware-accepted
