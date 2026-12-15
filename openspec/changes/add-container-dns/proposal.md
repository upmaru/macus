# Proposal

## Why

On macOS today a Macus workload is reachable only through the gateway's Incus and Docker APIs. A browser, `psql` or `curl` on the Mac cannot open `web.macus.internal`, or reach a container's address at all, because the containers sit on the Incus bridge inside the VM behind Apple's NAT. The current `host-integration` spec defers "workload service forwarding and custom DNS" to the future. OrbStack users expect both, and the gap assessment on 2026-12-05 ranks reachability from macOS as the largest blocker to switching.

Zack decided on 2026-12-05 that container DNS is built into Macus and the exOS appliance. Agents and people do not set it up by improvising Caddy. One Macus API turns it on and off, and the UI button and the MCP operation both call that API.

## What Changes

- **One domain, owned by Macus.** Workloads get names under `macus.internal`. `.internal` is permanently reserved for private use by ICANN (board resolution 2024.07.29.06). `.local` is refused because macOS sends it to multicast DNS.
  - Incus instance in the default project: `<instance>.macus.internal`
  - Incus instance in another project: `<instance>.<project>.macus.internal`
  - Docker container, native or nested: `<container>.docker.macus.internal`
  - Compose service: `<service>.<compose project>.docker.macus.internal`
- **A name server in the Macus server.** The Elixir server answers queries for the domain on `127.0.0.1` only, on a fixed high port. It builds its records from Incus instance state across all projects and from the Docker engines. It does not write to the guest or change Incus network configuration.
- **macOS sends the domain to it.** `/etc/resolver/macus.internal` names `127.0.0.1` and that port. Every macOS lookup through the system resolver (`getaddrinfo`, browsers, `curl`, `ssh`) then resolves workload names.
- **The Mac reaches the Incus bridge directly.** A host route sends the bridge subnet through the VM's NAT address. A container's own address then works from the Mac for every port and protocol, as it does inside the VM. The route is installed after each VM start, because macOS removes it when the VM's NAT interface goes away.
- **A small privileged helper.** Resolver files and routes need root. The base install stays root-free. An explicit, one-time `sudo macus network helper install` installs a root LaunchDaemon that does only these two things, for the user who installed it, within strict limits.
- **One API, three callers.** The private runtime API gains `GET /runtime/network` and `PUT /runtime/network/dns`. The CLI (`macus network dns enable|disable|status`), the MCP runtime operations `macus_network_status`, `macus_network_dns_enable` and `macus_network_dns_disable`, and the future native app's button all call it. Enabling without the helper records the choice and reports `needs_helper` with the exact install command, because neither an agent nor a button can grant root.
- **Truthful status.** Status reports the name server, the resolver file, each bridge route and its conflicts. `macus doctor` reports the same.
- **DNS during the routing migration.** Design decision 10 describes how `route-workloads-through-exos` will switch record sources, protect default-project aliases and introduce loopback answers. That change owns implementation and acceptance.


## Capabilities

### New Capabilities

- `container-dns`: names, the name server, the resolver file, bridge routes, the privileged helper, the API and its callers, and failure reporting.

### Modified Capabilities

- `host-integration`: "Network defaults" no longer defers custom DNS and workload reachability to the future.

## Impact

- **Swift:** runtime routes and configuration (`network.dns` in runtime configuration), the post-start network step, a new small executable target `macus-network-helper`, its install and uninstall commands, the CLI `network` command group, doctor and status.
- **Server:** a `Macus.DNS` supervisor with the UDP and TCP listener, the record cache fed by Incus events and the Docker engines, the runtime-document operations and their scopes.
- **Packaging:** the helper binary in `libexec` with its SHA-256 recorded in `macus-build.json`. The Homebrew formula installs it and does not install the LaunchDaemon.
- **Guest and exOS:** no change. The exOS appliance already enables IPv4 forwarding and leaves the NixOS firewall off (`macus-appliance` `nix/appliance.nix`), and the Alpine bootstrap sets `net.ipv4.ip_forward=1`. Hardware acceptance confirms the forwarding path on both.
- **Published ports:** this change does not forward ports to macOS `localhost`. That stays the separate published-ports change. With the bridge route, a nested-engine container's published port is already reachable at `<container>.docker.macus.internal:<port>`.
- **Not in this change:** HTTPS, label-driven hostnames and Caddy. They become a follow-up change, `add-local-ingress`, which builds on these names (design, "Follow-up: local ingress").
