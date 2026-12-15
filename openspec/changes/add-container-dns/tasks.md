# Tasks

## 1. Spikes (no product code)

- [ ] 1.1 On Apple Silicon with isolated state, add a manual route for the bridge subnet through the VM's `eth0` address and confirm a Mac TCP, UDP and ICMP connection reaches a container on the Alpine and exOS appliances, that replies are not masqueraded, and that the route disappears when the VM stops. Record the Incus nftables rules seen on each.
- [ ] 1.2 Confirm `GET /1.0/networks/eth0/state` reports the VM's DHCP address on both Incus channels.
- [ ] 1.3 Confirm a `/etc/resolver` file naming `127.0.0.1` and a high port reaches a test responder for `getaddrinfo`, Safari, `curl` and `ssh`, and record which tools bypass it.
- [ ] 1.4 Confirm a launchd socket-activated root daemon can read its peer's UID with `getpeereid`, and that routing-socket calls add and remove a route through `bridge100`.

## 2. Name server (server)

- [ ] 2.1 `Macus.DNS` supervisor, UDP and TCP listeners on `127.0.0.1`, `inet_dns` codec with fixtures and fuzzed input; refuse names outside the domain.
- [ ] 2.2 Record cache from Incus instances across projects, the lifecycle event stream, the 30-second resync and the bounded single-instance read.
- [ ] 2.3 Docker records: native containers from instance config, nested containers and Compose services from dockerd through the existing dialer, `SERVFAIL` when an engine is unreachable.
- [ ] 2.4 Name rules, skipped names and conflicts, with unit tests for every row of design decision 3.
- [ ] 2.5 Isolation test: a crashing name server leaves Incus, runtime, Docker and MCP routes working.

## 3. Helper (Swift)

- [ ] 3.1 `macus-network-helper` executable target: protocol 1 message, owner UID check, validation, routing-socket and resolver-file actions, ownership record. Unit tests with a fake routing table for every refusal in the spec.
- [ ] 3.2 `sudo macus network helper install|uninstall`: digest check against `macus-build.json`, copy to `/Library/PrivilegedHelperTools`, LaunchDaemon with socket activation, removal of everything installed.
- [ ] 3.3 Package the helper in `libexec` and record its digest; Homebrew caveats name the uninstall command.

## 4. Runtime API and callers

- [ ] 4.1 `network.dns` in runtime configuration, `GET /runtime/network`, serialized `PUT /runtime/network/dns`, and the status states.
- [ ] 4.2 Post-start network step: read the VM address and bridge subnets from Incus, send desired state, re-send on subnet change; never fail start.
- [ ] 4.3 CLI `macus network dns enable|disable`, `macus network status`, and doctor output.
- [ ] 4.4 MCP runtime operations `macus_network_status`, `macus_network_dns_enable`, `macus_network_dns_disable` with their scopes and manifest.
- [ ] 4.5 Docs: `docs/network.md` (names, enabling, helper, conflicts, tools that bypass the resolver), `docs/cli.md`, `docs/api.md`, README.
- [ ] 4.6 Run `Integration/scripts/check.sh` and strict OpenSpec validation (CI).

## 5. Hardware acceptance (Apple Silicon, isolated state, explicit opt-in)

- [ ] 5.1 On the Alpine and exOS appliances: resolve an instance, an instance in another project, a native Docker container and a nested Compose service through the system resolver; connect to a native container and a nested published port by name.
- [ ] 5.2 Restart the VM and confirm routes return; force a subnet conflict and confirm the report; disable and uninstall and confirm nothing remains.

## Follow-up

Design decision 10 maps the staged DNS rules to `route-workloads-through-exos` tasks 1.6, 2.3 and 5.2. Implementation and hardware acceptance remain there.
